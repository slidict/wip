using System.Text.RegularExpressions;
using Wip.Configuration;
using Wip.Execution;
using Wip.Platform;
using Wip.Yaml;

namespace Wip.Tests;

/// <summary>
/// Pins what docs/tapes has to keep: one tape per wiki page with its recorded GIF, a
/// shell that actually renders on the Windows recording host, the visual settings
/// shared with docs/demo.tape, and no infrastructure details in assets that ship
/// publicly. Recording needs VHS, ttyd and FFmpeg, so CI checks the sources and the
/// committed GIFs rather than rendering them.
/// </summary>
public class WikiTapeTests
{
    public static readonly string[] Slugs =
    [
        "getting-started", "wip-up", "wip-build", "wip-shell", "wip-logs", "wip-sync", "wip-sandbox", "wip-security-scan",
        "wip-init", "wip-ps", "wip-config", "wip-volume", "wip-doctor",
        "wip-version", "wip-help", "wip-manual", "wip-stop", "wip-restart", "wip-down", "wip-exec", "wip-run",
        "wip-dispatch", "wip-sandbox-relay", "wip-help-ai", "wip-init-ai",
    ];

    // Takes that run Ollama and wip inside the llm sandbox of docs/tapes/llm.yml.
    public static readonly string[] LocalAiSlugs = ["wip-help-ai", "wip-init-ai"];

    // Settings the tapes share with docs/demo.tape so every recording looks the same.
    private static readonly string[] SharedSettings =
    [
        "FontSize", "Width", "Height", "Theme", "Padding", "TypingSpeed",
    ];

    // docs/tapes ships in a public repository and the wiki links straight to its raw URLs.
    // The tracker's name comes from PrivateTrackerReferenceTests rather than being written
    // here: that test searches every tracked file for it, and this repository is public, so
    // the name is assembled at run time instead of appearing in any file. The relay and its
    // Herdr upstream are public features that the wip-sandbox-relay take shows, so their names
    // are not markers.
    private static readonly string[] PrivateMarkers =
    [
        "worktrees", PrivateTrackerReferenceTests.PrivateTracker,
        "claude-main", "codex1", "agy3",
        @"c:\users", "c:/users", "/home/", "/root/",
    ];

    private static string TapesDirectory { get; } = FindTapesDirectory();

    public static IEnumerable<object[]> SlugCases => Slugs.Select(slug => new object[] { slug });

    public static IEnumerable<object[]> LocalAiSlugCases => LocalAiSlugs.Select(slug => new object[] { slug });

    public static IEnumerable<object[]> PublicFileCases =>
        Directory.EnumerateFiles(TapesDirectory)
            .Select(path => Path.GetFileName(path))
            .Where(name => !name.EndsWith(".gif", StringComparison.OrdinalIgnoreCase))
            .Order(StringComparer.Ordinal)
            .Select(name => new object[] { name });

    [Fact]
    public void ExactlyTheNamedTapesAreShipped()
    {
        Assert.Equal(
            Slugs.Order(),
            Directory.EnumerateFiles(TapesDirectory, "*.tape")
                .Select(Path.GetFileNameWithoutExtension).Order());
    }

    [Theory]
    [MemberData(nameof(SlugCases))]
    public void TapeWritesItsOwnGif(string slug)
    {
        Assert.Contains($"Output docs/tapes/{slug}.gif", ReadTape(slug));
    }

    /// <summary>
    /// The wiki links to https://raw.githubusercontent.com/.../docs/tapes/&lt;slug&gt;.gif, so a
    /// missing recording is a broken image on a published page, not a local inconvenience.
    /// </summary>
    [Theory]
    [MemberData(nameof(SlugCases))]
    public void TapeShipsItsRecordedGif(string slug)
    {
        var path = Path.Combine(TapesDirectory, $"{slug}.gif");
        Assert.True(File.Exists(path), $"Missing recorded GIF: docs/tapes/{slug}.gif");
    }

    /// <summary>
    /// The manual take masks the account's cache path in its hidden setup, so the GIF shows
    /// only the command a reader would type.
    /// </summary>
    [Fact]
    public void ManualTakeMasksTheCachePathOutOfSight()
    {
        var tape = ReadTape("wip-manual");
        var show = tape.LastIndexOf("\nShow\n", StringComparison.Ordinal);
        Assert.True(show >= 0, "docs/tapes/wip-manual.tape has no Show line");
        var hidden = tape[..show];
        var visible = tape[show..];

        Assert.Contains("function global:wip", hidden);
        Assert.Contains("-CommandType Application", hidden);
        Assert.Contains("2>&1", hidden);
        Assert.Contains("-replace [regex]::Escape($env:LOCALAPPDATA)", hidden);
        Assert.Contains("%LOCALAPPDATA%", hidden);
        Assert.Equal(
            ["Type \"wip manual\""],
            Regex.Matches(visible, "^Type.*$", RegexOptions.Multiline).Select(match => match.Value));
    }

    [Fact]
    public void RecordedGifsAreNotIgnored()
    {
        Assert.False(File.Exists(Path.Combine(TapesDirectory, ".gitignore")));
    }

    /// <summary>
    /// Measured on a Windows recording host (VHS 0.12.1, ttyd 1.7.7, FFmpeg 9.0.2):
    /// a tape with Set Shell "bash" renders a GIF with no text in any frame, while the
    /// same tape with PowerShell renders normally. Windows is wip's shipping target.
    /// </summary>
    [Theory]
    [MemberData(nameof(SlugCases))]
    public void TapeRecordsInPowerShell(string slug)
    {
        Assert.Contains("Set Shell \"powershell\"", ReadTape(slug));
    }

    [Theory]
    [MemberData(nameof(SlugCases))]
    public void TapeKeepsTheSharedVisualSettings(string slug)
    {
        var demo = ReadFile(Path.Combine(TapesDirectory, "..", "demo.tape"));
        var tape = ReadTape(slug);
        foreach (var setting in SharedSettings)
        {
            var expected = SettingLine(demo, setting);
            Assert.Contains(expected, tape);
        }
    }

    [Theory]
    [MemberData(nameof(SlugCases))]
    public void ReadmeMapsTheTapeToItsWikiPage(string slug)
    {
        Assert.Contains(slug, Readme());
    }

    [Fact]
    public void ReadmeNamesTheRecordingToolchain()
    {
        var readme = Readme();
        foreach (var tool in new[] { "VHS", "ttyd", "FFmpeg" })
        {
            Assert.Contains(tool, readme, StringComparison.OrdinalIgnoreCase);
        }
    }

    [Fact]
    public void ReadmeShowsHowTheWikiReferencesARecording()
    {
        Assert.Contains("https://raw.githubusercontent.com/slidict/wip/main/docs/tapes/", Readme());
    }

    [Fact]
    public void EveryTapeHasAFixtureAndPreparationStep()
    {
        Assert.True(File.Exists(Path.Combine(TapesDirectory, "wip.yml")));
        Assert.True(File.Exists(Path.Combine(TapesDirectory, "prepare.sh")));
        foreach (var slug in Slugs)
        {
            Assert.Contains(slug, ReadFile(Path.Combine(TapesDirectory, "prepare.sh")));
        }
    }

    /// <summary>
    /// The local AI takes record a model answering with no way out: the model is fetched by
    /// llm-pull through the egress gateway, and llm, where Ollama and wip run, is on an
    /// internal network with CPU and memory limits. The fixture loads through the same
    /// parser and validation as any wip.yml.
    /// </summary>
    [Fact]
    public void LocalAiFixtureKeepsTheRunningSandboxOffline()
    {
        var path = Path.Combine(TapesDirectory, "llm.yml");
        var resources = new Config(YamlLoader.LoadText(ReadFile(path), allowAliases: false, path), path).SandboxResources;
        var networks = resources.Networks.ToDictionary(network => network.Name);
        var volume = Assert.Single(resources.Volumes);
        Assert.Equal("llm-models", volume.Name);
        Assert.True(volume.Persistent);

        var pull = Assert.Single(resources.Sandboxes, sandbox => sandbox.Name == "llm-pull");
        Assert.False(networks[pull.Network!].Internal);
        Assert.NotNull(networks[pull.Network!].Egress);
        Assert.Equal(["llm-models"], pull.Volumes);

        var llm = Assert.Single(resources.Sandboxes, sandbox => sandbox.Name == "llm");
        Assert.True(networks[llm.Network!].Internal);
        Assert.Equal(["llm-models"], llm.Volumes);
        // A hosted Windows runner has 4 vCPUs. With all four given to llm, a recording run
        // lost its runner, so llm leaves one to the runner and VHS.
        Assert.Equal(new SandboxResources("3", 3_000_000_000, "4g", 4L * 1024 * 1024 * 1024), llm.Resources);

        // prepare.sh checks the same values in the inspect output.
        var prepare = ReadFile(Path.Combine(TapesDirectory, "prepare.sh"));
        Assert.Contains("$nano_cpus != 3000000000 || $memory != 4294967296", prepare);
        // More Ollama threads than the CPU quota stalls generation, so the model's num_thread
        // follows the declared cpus.
        Assert.Matches($"(?m)^llm_threads={llm.Resources!.Cpus}$", prepare);
    }

    /// <summary>
    /// prepare.sh builds the llm image with <c>wip build</c>, which starts from the primary
    /// container's settings: without <c>container:</c> and its dependencies entry it stops
    /// before calling the backend. This follows CliContext.Build up to the wslc command line.
    /// </summary>
    [Fact]
    public void LocalAiFixtureBuildsTheImageItsSandboxesRun()
    {
        var path = Path.Combine(TapesDirectory, "llm.yml");
        var config = new Config(YamlLoader.LoadText(ReadFile(path), allowAliases: false, path), path);
        var settings = Assert.IsType<OrderedDictionary<string, object?>>(config.Command("build"));
        Assert.Equal("llm-context", settings["context"]);

        // CliContext.StageAndBuild hands wslc the staged context as ".".
        var staged = RubyValue.Merge(settings, null);
        staged["context"] = ".";
        var command = new CommandBuilder("wslc.exe", config, new BuildEnvironment()).Build(staged, []);

        Assert.Equal(["wslc.exe", "build", "-t", "wip-tapes-llm:latest", "."], command);
        Assert.All(config.SandboxResources.Sandboxes, sandbox => Assert.Equal("wip-tapes-llm:latest", sandbox.Image));
    }

    /// <summary>
    /// llm has no route out, so wip help --ai there answers from the manual only if llm-pull
    /// downloaded it to the volume first. The take then fails unless the answer names the
    /// command the manual gives, so a wrong answer is never committed as a demo.
    /// </summary>
    [Fact]
    public void HelpAiTakeAnswersFromTheManualAndChecksTheAnswer()
    {
        var path = Path.Combine(TapesDirectory, "llm.yml");
        var mount = Assert.Single(new Config(YamlLoader.LoadText(ReadFile(path), allowAliases: false, path), path)
            .SandboxResources.Volumes).Mount;
        var dockerfile = ReadFile(Path.Combine(TapesDirectory, "llm.Dockerfile"));
        var dataHome = Regex.Match(dockerfile, @"XDG_DATA_HOME=(\S+)");
        Assert.True(dataHome.Success, "docs/tapes/llm.Dockerfile sets no XDG_DATA_HOME");
        Assert.StartsWith(mount + "/", dataHome.Groups[1].Value);
        Assert.Contains("llm-pull -- sh -c 'mkdir -p \"$XDG_DATA_HOME\" && wip manual'", ReadFile(Path.Combine(TapesDirectory, "prepare.sh")));

        var check = Regex.Match(ReadTape("wip-help-ai"), @"^Wait\+Screen@\S+ /(.+)/$", RegexOptions.Multiline);
        Assert.True(check.Success, "docs/tapes/wip-help-ai.tape does not check the answer");
        var answer = new Regex(check.Groups[1].Value);
        Assert.Matches(answer, "use the `wip sandbox stop` command");
        Assert.Matches(answer, "use the `wip sand\nbox stop` command");
        Assert.DoesNotMatch(answer, "wip stop sandbox");
        // The typed question must not satisfy the check on its own.
        var question = Regex.Match(ReadTape("wip-help-ai"), @"^Type `(.*\bwip help --ai\b.*)`$", RegexOptions.Multiline);
        Assert.True(question.Success, "docs/tapes/wip-help-ai.tape types no wip help --ai command");
        Assert.DoesNotMatch(answer, question.Groups[1].Value);
    }

    /// <summary>
    /// When the runner is lost, the workflow never uploads the take logs. It copies them into
    /// the live job log while they are written, so what happened before stays readable.
    /// </summary>
    [Fact]
    public void RecordingWorkflowStreamsTheTakeLogsToTheJobLog()
    {
        var workflow = ReadFile(Path.Combine(TapesDirectory, "..", "..", ".github", "workflows", "record-tapes.yml"));
        Assert.Contains("tail -n +1 -F \"$1\"", workflow);
        foreach (var log in new[] { "prepare_log", "vhs_log" })
        {
            Assert.Matches(
                $@"follow_log ""\${log}""\s+timeout [^\n]*\n[^\n]*> ""\${log}"" 2>&1 \|\| status=\$\?\s+stop_follow",
                workflow);
        }
    }

    [Theory]
    [MemberData(nameof(LocalAiSlugCases))]
    public void LocalAiTapeAsksThePreparedModelInsideTheSandbox(string slug)
    {
        var model = Regex.Match(ReadFile(Path.Combine(TapesDirectory, "prepare.sh")), "^llm_demo_model=(\\S+)$", RegexOptions.Multiline);
        Assert.True(model.Success, "docs/tapes/prepare.sh sets no llm_demo_model");
        var tape = ReadTape(slug);
        Assert.Contains("Type \"wip sandbox exec --interactive llm -- bash --norc\"", tape);
        Assert.Contains($"WIP_AI_BASE_URL=http://localhost:11434/v1 WIP_AI_MODEL={model.Groups[1].Value}\"", tape);
        // Every visible wip command inside the sandbox is bounded.
        var inside = Regex.Matches(tape, "^Type.*\\bwip (help|init)\\b.*$", RegexOptions.Multiline);
        Assert.NotEmpty(inside);
        Assert.All(inside, line => Assert.Contains("timeout --foreground ", line.Value));
        // llm-take.sh verify reads the exit status the hidden teardown leaves behind.
        var hidden = tape[tape.LastIndexOf("\nHide\n", StringComparison.Ordinal)..];
        Assert.Contains("echo $? > /tmp/take.status; exit", hidden);
    }

    // GIFs are binary assets: their presence is checked above, never their bytes as text.
    [Theory]
    [MemberData(nameof(PublicFileCases))]
    public void PublicAssetsCarryNoInternalDetails(string name)
    {
        var text = ReadFile(Path.Combine(TapesDirectory, name));
        for (var position = 0; position < PrivateMarkers.Length; position += 1)
        {
            // Neither the marker nor the file's text is in the message. Assert.DoesNotContain
            // prints both on failure, and this runs in a public repository's CI: the one time
            // it fires is the one time the private string must not be echoed. The index says
            // which marker without naming it.
            Assert.True(
                !text.Contains(PrivateMarkers[position], StringComparison.OrdinalIgnoreCase),
                $"docs/tapes/{name} contains private marker #{position}, which the wiki serves as a raw URL.");
        }
    }

    private sealed class BuildEnvironment : IEnvironment
    {
        public bool IsInteractive => false;

        public bool IsWsl2 => true;

        public string Architecture => "linux/amd64";
    }

    private static string ReadTape(string slug) => ReadFile(Path.Combine(TapesDirectory, $"{slug}.tape"));

    private static string Readme() => ReadFile(Path.Combine(TapesDirectory, "README.md"));

    private static string ReadFile(string path) => File.ReadAllText(path).Replace("\r\n", "\n");

    private static string SettingLine(string tape, string setting)
    {
        var match = Regex.Match(tape, $"^Set {setting} .+$", RegexOptions.Multiline);
        Assert.True(match.Success, $"docs/demo.tape has no 'Set {setting}' line to align with");
        return match.Value;
    }

    private static string FindTapesDirectory()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null)
        {
            var candidate = Path.Combine(directory.FullName, "docs", "tapes");
            if (Directory.Exists(candidate))
            {
                return candidate;
            }

            directory = directory.Parent;
        }

        throw new DirectoryNotFoundException(
            $"Could not find docs/tapes walking up from {AppContext.BaseDirectory}");
    }
}
