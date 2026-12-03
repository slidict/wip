using System.Text.Json;
using Wip.Configuration;
using Wip.Execution;
using Wip.Yaml;

namespace Wip.Tests;

/// <summary>
/// Declared resource and privilege limits, asserted without WSLC. The point is not that the
/// happy path passes flags, but that nothing runs or is entered unless inspect shows the
/// backend recorded every declared limit, and that a sandbox without the blocks is untouched.
/// </summary>
public class SandboxSecurityTests
{
    private const string Header = """
        version: 1
        resource_namespace: test
        networks:
          - name: scan
            internal: true
        sandboxes:
          - name: first
            image: fixture:latest
        """;

    private const string Limits = """

            resources:
              cpus: '1.5'
              memory: 512m
            security:
              user: '1000:1000'
              cap_drop: [ALL]
        """;

    private static Config Load(string yaml) => new(YamlLoader.LoadText(yaml, allowAliases: false));
    private static SandboxSettings Settings(string suffix = Limits) => Load(Header + suffix).SandboxResources;
    private static SandboxDefinition First(string suffix) => Settings(suffix).Sandboxes.Single();

    // --- configuration --------------------------------------------------------------

    [Fact]
    public void SupportedKeysParseToExactValues()
    {
        var sandbox = First("""

                resources:
                  cpus: '1.5'
                  memory: 512m
                security:
                  user: '1000:1000'
                  cap_drop: [net_raw, CAP_Chown]
            """);
        Assert.Equal(new SandboxResources("1.5", 1_500_000_000L, "512m", 512L * 1024 * 1024), sandbox.Resources);
        Assert.Equal("1000:1000", sandbox.Security!.User);
        Assert.Equal(["NET_RAW", "CHOWN"], sandbox.Security.CapDrop);
    }

    [Theory]
    [InlineData("0.01", 10_000_000L)]
    [InlineData("1.000000001", 1_000_000_001L)]
    [InlineData("2", 2_000_000_000L)]
    [InlineData("0.25", 250_000_000L)]
    public void CpusConvertsExactlyWithoutAFloat(string cpus, long nanoCpus) =>
        Assert.Equal(nanoCpus, First($"\n    resources:\n      cpus: '{cpus}'").Resources!.NanoCpus);

    [Theory]
    [InlineData("6m", 6_291_456L)]
    [InlineData("6144k", 6_291_456L)]
    [InlineData("6291456b", 6_291_456L)]
    [InlineData("2g", 2L * 1024 * 1024 * 1024)]
    public void MemoryUsesBinaryUnits(string memory, long bytes) =>
        Assert.Equal(bytes, First($"\n    resources:\n      memory: {memory}").Resources!.MemoryBytes);

    [Theory]
    [InlineData("cpus: '0.009'", "cpus must be at least 0.01")]
    [InlineData("cpus: '0.009999999'", "cpus must be at least 0.01")]
    [InlineData("memory: 5m", "memory must be at least 6m (6291456 bytes)")]
    [InlineData("memory: 6143k", "memory must be at least 6m (6291456 bytes)")]
    [InlineData("memory: 6291455b", "memory must be at least 6m (6291456 bytes)")]
    public void ValuesBelowWhatWslcAcceptsAreRejectedAtLoad(string value, string message) =>
        Assert.Contains($"sandboxes.first.resources.{message}", Assert.Throws<ConfigException>(() => Settings("\n    resources:\n      " + value)).Message);

    [Theory]
    [InlineData("1.005", 1_004_999_999L)]
    [InlineData("2.01", 2_009_999_999L)]
    public void CpusThatWslcWouldRecordDifferentlyAreRejectedWithANeighbourThatRoundTrips(string cpus, long recorded)
    {
        var error = Assert.Throws<ConfigException>(() => Settings($"\n    resources:\n      cpus: '{cpus}'"));
        Assert.Contains($"sandboxes.first.resources.cpus '{cpus}' cannot be verified: WSLC would record {recorded} nanocpus", error.Message);
        var neighbour = System.Text.RegularExpressions.Regex.Match(error.Message, "such as '([0-9.]+)'").Groups[1].Value;
        Assert.NotEqual("", neighbour);
        var accepted = First($"\n    resources:\n      cpus: '{neighbour}'").Resources!;
        Assert.Equal(SandboxSettings.WslcNanoCpus(neighbour), accepted.NanoCpus);
    }

    [Theory]
    [InlineData("0.3", 300_000_000L)]
    [InlineData("1.5", 1_500_000_000L)]
    [InlineData("0.123456789", 123_456_789L)]
    [InlineData("0.29", 290_000_000L)]
    [InlineData("3.3", 3_300_000_000L)]
    public void CpusThatRoundTripThroughWslcAreAccepted(string cpus, long nanoCpus)
    {
        Assert.Equal(nanoCpus, SandboxSettings.WslcNanoCpus(cpus));
        Assert.Equal(nanoCpus, First($"\n    resources:\n      cpus: '{cpus}'").Resources!.NanoCpus);
    }

    [Theory]
    [InlineData("resources", "cpus", "0.5")]
    [InlineData("resources", "memory", "512m")]
    [InlineData("security", "user", "1000")]
    [InlineData("security", "user", "1000:1000")]
    public void ATrailingNewlineIsRejectedWhileTheSameValueLoads(string block, string key, string value)
    {
        // Double-quoted YAML, so \n is a real line feed in the value. `$` would match before it.
        var error = Assert.Throws<ConfigException>(() => Settings($"\n    {block}:\n      {key}: \"{value}\\n\""));
        Assert.Contains($"sandboxes.first.{block}.{key}", error.Message);
        Assert.Throws<ConfigException>(() => Settings($"\n    {block}:\n      {key}: \"{value} \""));
        var loaded = First($"\n    {block}:\n      {key}: \"{value}\"");
        Assert.Equal(value, block == "security" ? loaded.Security!.User : key == "cpus" ? loaded.Resources!.Cpus : loaded.Resources!.Memory);
    }

    [Theory]
    [InlineData("security", "seccomp")]
    [InlineData("resources", "disk")]
    public void ANameKeyInsideABlockDoesNotMoveTheErrorLocation(string block, string key)
    {
        var error = Assert.Throws<ConfigException>(() => Settings($"\n    {block}:\n      name: elsewhere\n      {key}: true"));
        Assert.Contains($"sandboxes.first.{block}.{key} is not supported", error.Message);
        Assert.DoesNotContain("elsewhere", error.Message);
    }

    [Fact]
    public void OneKeyPerBlockIsEnough()
    {
        var sandbox = First("\n    security:\n      user: '0'");
        Assert.Null(sandbox.Resources);
        Assert.Equal(new SandboxSecurity("0", null), sandbox.Security);
    }

    [Theory]
    [InlineData("resources:\n      cpus: 1.5", "cpus")]
    [InlineData("resources:\n      cpus: 2", "cpus")]
    [InlineData("resources:\n      cpus: '0'", "cpus")]
    [InlineData("resources:\n      cpus: '-1'", "cpus")]
    [InlineData("resources:\n      cpus: '1.1234567891'", "cpus")]
    [InlineData("resources:\n      cpus: 'two'", "cpus")]
    [InlineData("resources:\n      memory: '512'", "memory")]
    [InlineData("resources:\n      memory: 512M", "memory")]
    [InlineData("resources:\n      memory: 0m", "memory")]
    [InlineData("resources:\n      memory: 512mb", "memory")]
    [InlineData("resources:\n      memory: 512", "memory")]
    [InlineData("resources:\n      memory: 99999999999g", "memory")]
    [InlineData("security:\n      user: nobody", "user")]
    [InlineData("security:\n      user: '1000:'", "user")]
    [InlineData("security:\n      user: '01'", "user")]
    [InlineData("security:\n      user: 1000", "user")]
    [InlineData("security:\n      user: '4294967295'", "user")]
    [InlineData("security:\n      cap_drop: []", "cap_drop")]
    [InlineData("security:\n      cap_drop: ALL", "cap_drop")]
    [InlineData("security:\n      cap_drop: [NOT_A_CAP]", "cap_drop")]
    [InlineData("security:\n      cap_drop: [ALL, NET_RAW]", "cap_drop")]
    [InlineData("security:\n      cap_drop: [NET_RAW, cap_net_raw]", "cap_drop")]
    [InlineData("resources: {}", "resources")]
    [InlineData("security: {}", "security")]
    [InlineData("resources:\n      ulimits: {nproc: 64}", "resources")]
    [InlineData("security: [ALL]", "security")]
    public void InvalidValuesAreRejectedAtLoad(string block, string key)
    {
        var error = Assert.Throws<ConfigException>(() => Settings("\n    " + block));
        Assert.Contains(key, error.Message);
    }

    [Theory]
    [InlineData("read_only_root", "--read-only")]
    [InlineData("writable_paths", "--read-only")]
    [InlineData("tmpfs", "--read-only")]
    [InlineData("no_new_privileges", "--security-opt")]
    [InlineData("seccomp", "--security-opt")]
    [InlineData("pids_limit", "--pids-limit")]
    [InlineData("processes", "nproc")]
    [InlineData("disk", "--storage-opt")]
    [InlineData("swap", "swap")]
    [InlineData("egress", "egress filtering")]
    [InlineData("cap_add", "widens")]
    public void UnsupportedControlsAreRejectedByNameWhateverTheValue(string key, string reason)
    {
        foreach (var value in new[] { "true", "false", "[NET_RAW]", "'1'" })
        {
            foreach (var (block, path) in new[] { ("security:\n      ", "sandboxes.first.security"), ("resources:\n      ", "sandboxes.first.resources"), ("", "sandboxes.first") })
            {
                var error = Assert.Throws<ConfigException>(() => Settings($"\n    {block}{key}: {value}"));
                Assert.Contains($"{path}.{key} is not supported", error.Message);
                Assert.Contains(reason, error.Message);
            }
        }
    }

    [Fact]
    public void EgressOnANetworkIsRejectedByName()
    {
        var error = Assert.Throws<ConfigException>(() => Load("""
            version: 1
            resource_namespace: test
            networks:
              - name: scan
                internal: true
                egress: [example.com]
            """));
        Assert.Contains("networks.scan.egress is not supported", error.Message);
    }

    [Fact]
    public void RejectedConfigurationNeverReachesTheBackend()
    {
        var calls = 0;
        SandboxBackend backend = (_, _, _) => { calls++; return new(0, ""); };
        Assert.Throws<ConfigException>(() => new SandboxLifecycle(Settings("\n    security:\n      cap_add: [NET_ADMIN]"), backend));
        Assert.Equal(0, calls);
    }

    [Fact]
    public void BlocksRoundTripThroughNormalizedOutput()
    {
        var original = Load(Header + "\n    resources:\n      cpus: '0.5'\n    security:\n      cap_drop: [cap_net_raw]");
        var mapping = original.ToMapping();
        var sandbox = Assert.IsType<OrderedDictionary<string, object?>>(Assert.IsType<List<object?>>(mapping["sandboxes"]).Single());
        var resources = Assert.IsType<OrderedDictionary<string, object?>>(sandbox["resources"]);
        Assert.Equal(["cpus"], resources.Keys);
        var security = Assert.IsType<OrderedDictionary<string, object?>>(sandbox["security"]);
        Assert.Equal(["cap_drop"], security.Keys);
        Assert.Equal(new List<object?> { "NET_RAW" }, security["cap_drop"]);

        var projected = RubyValue.NewMapping();
        foreach (var key in new[] { "resource_namespace", "networks", "sandboxes" }) projected[key] = mapping[key];
        var restored = Load(YamlWriter.Dump(projected)).SandboxResources.Sandboxes.Single();
        Assert.Equal(original.SandboxResources.Sandboxes.Single().Resources, restored.Resources);
        Assert.Equal(original.SandboxResources.Sandboxes.Single().Security!.CapDrop, restored.Security!.CapDrop);
    }

    [Fact]
    public void SandboxesWithoutBlocksNormalizeExactlyAsBefore()
    {
        var sandbox = Assert.IsType<OrderedDictionary<string, object?>>(
            Assert.IsType<List<object?>>(Load(Header).ToMapping()["sandboxes"]).Single());
        Assert.Equal(["name", "image", "volumes"], sandbox.Keys);
    }

    // --- lifecycle --------------------------------------------------------------------

    private static readonly string BackendName = SandboxLifecycle.BackendName("test", "first");
    private const string Owner = "io.slidict.wip.owner=v1:test:sandbox:first";

    /// <summary>
    /// A WSLC stand-in that records the limits from create/run argv, the way WSLC 3.0.5 was
    /// measured to: values verbatim, names as passed. <c>IgnoreLimits</c> models a backend
    /// that accepts the flags and records none of them.
    /// </summary>
    private sealed class Fake
    {
        public readonly List<string[]> Calls = [];
        public bool Exists;
        public string State = "running";
        public bool IgnoreLimits;
        public bool HostConfig = true;
        public long NanoCpus;
        public long Memory;
        public string User = "";
        public string[]? CapDrop;
        public string[]? Cmd;
        public string[]? Entrypoint;
        public int RemoveCode;

        public SandboxCommandResult Run(IReadOnlyList<string> argv, TimeSpan timeout, SandboxConsoleMode console)
        {
            Calls.Add(argv.ToArray());
            switch (argv[0])
            {
                case "list":
                    return new(0, Exists ? JsonSerializer.Serialize(new[] { new { Id = "backend-id", Name = BackendName, State } }) : "[]");
                case "inspect":
                    var record = new Dictionary<string, object?>
                    {
                        ["Id"] = "backend-id",
                        ["Name"] = BackendName,
                        ["State"] = State,
                        ["Labels"] = new Dictionary<string, string> { [SandboxLifecycle.OwnerLabel] = "v1:test:sandbox:first" },
                        ["Config"] = new Dictionary<string, object?> { ["User"] = User, ["Cmd"] = Cmd, ["Entrypoint"] = Entrypoint },
                    };
                    if (HostConfig) record["HostConfig"] = new Dictionary<string, object?> { ["NanoCpus"] = NanoCpus, ["Memory"] = Memory, ["CapDrop"] = CapDrop };
                    return new(0, JsonSerializer.Serialize(new[] { record }));
                case "create" or "run":
                    Exists = true;
                    State = argv[0] == "create" ? "created" : "running";
                    if (!IgnoreLimits) Record(argv);
                    var image = argv.ToList().IndexOf("fixture:latest");
                    Cmd = image >= 0 && image + 1 < argv.Count ? argv.Skip(image + 1).ToArray() : null;
                    var entrypoint = argv.ToList().IndexOf("--entrypoint");
                    Entrypoint = entrypoint >= 0 ? [argv[entrypoint + 1]] : null;
                    return new(0, "");
                case "start":
                    State = "running";
                    return new(0, "");
                case "remove":
                    if (RemoveCode == 0) Exists = false;
                    return new(RemoveCode, "");
                default:
                    return new(0, "");
            }
        }

        private void Record(IReadOnlyList<string> argv)
        {
            var drops = new List<string>();
            for (var i = 0; i < argv.Count - 1; i++)
            {
                switch (argv[i])
                {
                    case "--cpus": NanoCpus = SandboxSettings.NanoCpus(argv[i + 1])!.Value; break;
                    case "-m": Memory = SandboxSettings.MemoryBytes(argv[i + 1])!.Value; break;
                    case "-u": User = argv[i + 1]; break;
                    case "--cap-drop": drops.Add(argv[i + 1]); break;
                }
            }
            CapDrop = drops.Count == 0 ? null : [.. drops];
        }

        public bool Ran(string verb) => Calls.Any(c => c[0] == verb);
    }

    [Fact]
    public void BlocksCreateInspectAndOnlyThenStart()
    {
        var fake = new Fake();
        Assert.Equal(0, new SandboxLifecycle(Settings(), fake.Run).Create("first"));

        var create = Assert.Single(fake.Calls, c => c[0] == "create");
        Assert.Equal(new[]
        {
            "create", "--name", BackendName, "--label", Owner,
            "--cpus", "1.5", "-m", "512m", "-u", "1000:1000", "--cap-drop", "ALL",
            "fixture:latest",
        }, create);
        Assert.False(fake.Ran("run"), "a sandbox with limits must not be started before they are verified");
        var verbs = fake.Calls.Select(c => c[0]).ToList();
        var createAt = verbs.IndexOf("create");
        var startAt = verbs.IndexOf("start");
        Assert.True(verbs.IndexOf("inspect", createAt) is var inspectAt && inspectAt > createAt && inspectAt < startAt,
            "inspect must come between create and start");
        Assert.Equal(new[] { "start", "backend-id" }, fake.Calls[startAt]);
    }

    [Fact]
    public void LimitOptionsPrecedeTheEntrypointAndTheImage()
    {
        var fake = new Fake();
        var lifecycle = new SandboxLifecycle(Settings("\n    entrypoint: sleep\n    command: [infinity]\n    security:\n      user: '1000'"), fake.Run);
        Assert.Equal(0, lifecycle.Create("first"));
        var create = Assert.Single(fake.Calls, c => c[0] == "create");
        Assert.Equal(new[] { "-u", "1000", "--entrypoint", "sleep", "fixture:latest", "infinity" }, create.TakeLast(6));
    }

    [Theory]
    [InlineData("resources.cpus (declared 1.5, inspected 0)")]
    [InlineData("resources.memory (declared 512m = 536870912 bytes, inspected 0 bytes)")]
    [InlineData("security.user (declared 1000:1000, inspected '')")]
    [InlineData("security.cap_drop (declared [ALL], inspected [])")]
    public void AFreshContainerWithoutTheRecordedLimitsIsRemovedUnstarted(string mismatch)
    {
        var fake = new Fake { IgnoreLimits = true };
        var lifecycle = new SandboxLifecycle(Settings(), fake.Run);
        var error = Assert.Throws<WipException>(() => lifecycle.Create("first"));
        Assert.Contains("WSLC did not record the declared ", error.Message);
        Assert.Contains(mismatch, error.Message);
        Assert.Contains("removed without starting. Creating it again will not help", error.Message);
        Assert.DoesNotContain("sandbox create", error.Message);
        Assert.False(fake.Ran("start"));
        Assert.Contains(fake.Calls, c => c.SequenceEqual(new[] { "remove", "-f", "backend-id" }));
        Assert.Equal("not found", lifecycle.Status("first").State);
    }

    [Fact]
    public void ASecondCreateRepeatsTheBackendFailureRatherThanDriftAdvice()
    {
        var fake = new Fake { IgnoreLimits = true };
        var lifecycle = new SandboxLifecycle(Settings(), fake.Run);
        var first = Assert.Throws<WipException>(() => lifecycle.Create("first")).Message;
        var second = Assert.Throws<WipException>(() => lifecycle.Create("first")).Message;
        Assert.Equal(first, second);
        Assert.DoesNotContain("existing container does not carry", second);
        Assert.Equal(2, fake.Calls.Count(c => c[0] == "create"));
        Assert.False(fake.Ran("start"));
    }

    [Fact]
    public void AnUnstartedContainerThatCannotBeRemovedIsReported()
    {
        var fake = new Fake { IgnoreLimits = true, RemoveCode = 3 };
        var error = Assert.Throws<WipException>(() => new SandboxLifecycle(Settings(), fake.Run).Create("first"));
        Assert.Contains("removing the unstarted container failed (exit 3); inspect status before recovery", error.Message);
        Assert.DoesNotContain("will not help", error.Message);
        Assert.False(fake.Ran("start"));
    }

    [Fact]
    public void CapabilityNamesAreComparedVerbatim()
    {
        // WSLC records names as passed, so CAP_NET_RAW is not the NET_RAW wip passes.
        var fake = new Fake { Exists = true, CapDrop = ["CAP_NET_RAW"] };
        var lifecycle = new SandboxLifecycle(Settings("\n    security:\n      cap_drop: [NET_RAW]"), fake.Run);
        var error = Assert.Throws<WipException>(() => lifecycle.Create("first"));
        Assert.Contains("security.cap_drop (declared [NET_RAW], inspected [CAP_NET_RAW])", error.Message);
    }

    [Theory]
    [InlineData("running")]
    [InlineData("exited")]
    [InlineData("created")]
    public void AContainerCreatedBeforeTheDeclarationIsRefusedOnReuse(string state)
    {
        var fake = new Fake { Exists = true, State = state };
        var error = Assert.Throws<WipException>(() => new SandboxLifecycle(Settings(), fake.Run).Create("first"));
        Assert.Contains("existing container does not carry the declared", error.Message);
        Assert.Contains("run sandbox destroy, confirm absence, then sandbox create", error.Message);
        Assert.False(fake.Ran("start") || fake.Ran("create") || fake.Ran("run"));
    }

    [Fact]
    public void AnInspectRecordWithoutHostConfigNeverMatchesADeclaration()
    {
        var fake = new Fake { Exists = true, HostConfig = false, User = "1000:1000" };
        var error = Assert.Throws<WipException>(() => new SandboxLifecycle(Settings(), fake.Run).Create("first"));
        Assert.Contains("resources.cpus (declared 1.5, inspected nothing)", error.Message);
    }

    [Fact]
    public void DriftRefusesExecCaptureInteractiveAndAttach()
    {
        var fake = new Fake { Exists = true };
        var lifecycle = new SandboxLifecycle(Settings(), fake.Run);
        var refusals = new Action[]
        {
            () => lifecycle.Exec("first", ["true"], TimeSpan.FromSeconds(5)),
            () => lifecycle.ExecArguments("first", ["true"]),
            () => lifecycle.ExecInteractive("first", ["sh"], tty: false),
            () => lifecycle.Attach("first"),
        };
        foreach (var refusal in refusals)
            Assert.Contains("existing container does not carry the declared", Assert.Throws<WipException>(refusal).Message);
        Assert.False(fake.Ran("exec") || fake.Ran("attach"));
    }

    [Fact]
    public void AMatchingContainerIsReusedAndEntered()
    {
        var fake = new Fake { Exists = true, NanoCpus = 1_500_000_000, Memory = 536870912, User = "1000:1000", CapDrop = ["ALL"] };
        var lifecycle = new SandboxLifecycle(Settings(), fake.Run);
        Assert.Equal(0, lifecycle.Create("first"));
        Assert.Equal(0, lifecycle.Exec("first", ["true"], TimeSpan.FromSeconds(5)));
        Assert.Equal(0, lifecycle.Attach("first"));
        Assert.False(fake.Ran("create") || fake.Ran("run") || fake.Ran("start"));
    }

    [Fact]
    public void WithoutBlocksNothingIsAssertedAndRunIsUnchanged()
    {
        // No HostConfig at all and no declaration: behaves exactly as before the blocks existed.
        var existing = new Fake { Exists = true, HostConfig = false };
        var lifecycle = new SandboxLifecycle(Settings(""), existing.Run);
        Assert.Equal(0, lifecycle.Create("first"));
        Assert.Equal(0, lifecycle.Exec("first", ["true"], TimeSpan.FromSeconds(5)));
        Assert.Equal(0, lifecycle.Attach("first"));
        Assert.DoesNotContain(existing.Calls, c => c[0] is "create" or "start" or "run");

        var fresh = new Fake { HostConfig = false };
        Assert.Equal(0, new SandboxLifecycle(Settings(""), fresh.Run).Create("first"));
        Assert.Equal(new[] { "run", "--name", BackendName, "-d", "--label", Owner, "fixture:latest" },
            Assert.Single(fresh.Calls, c => c[0] == "run"));
        Assert.False(fresh.Ran("create") || fresh.Ran("start"));
    }
}
