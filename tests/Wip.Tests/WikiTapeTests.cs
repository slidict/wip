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
    /// command the manual gives, so a wrong answer is never committed as a demo. The check
    /// reads the whole captured answer, with whitespace folded, not the screen, which VHS
    /// stops reading once the answer scrolls.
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

        var takeScript = ReadFile(Path.Combine(TapesDirectory, "llm-take.sh"));
        var check = Regex.Match(takeScript, @"^help_answer_pattern='([^']+)'$", RegexOptions.Multiline);
        Assert.True(check.Success, "docs/tapes/llm-take.sh does not check the help answer");
        Assert.Contains("folded=$(tr -s '[:space:]' ' ' <<< \"$output\")", takeScript);
        Assert.Contains("grep -qF -- \"$help_answer_pattern\" <<< \"$folded\"", takeScript);
        // Fixed-string grep on the folded answer, as llm-take.sh runs it.
        static string Fold(string text) => Regex.Replace(text, @"\s+", " ");
        var pattern = check.Groups[1].Value;
        Assert.Contains(pattern, Fold("use the `wip sandbox stop` command"));
        Assert.Contains(pattern, Fold("use the `wip sandbox\nstop` command"));
        Assert.DoesNotContain(pattern, Fold("wip stop sandbox"));
        Assert.DoesNotContain(pattern, Fold("wip sandbox destroy"));
        // The captured output holds wip's output only, and the question alone must not pass.
        var question = Regex.Match(ReadTape("wip-help-ai"), @"^Type `(.*\bwip help --ai\b.*)`$", RegexOptions.Multiline);
        Assert.True(question.Success, "docs/tapes/wip-help-ai.tape types no wip help --ai command");
        Assert.EndsWith(" 2>&1 | tee /tmp/take.out", question.Groups[1].Value);
        Assert.Contains("\"How do I stop a sandbox?\"", question.Groups[1].Value);
        Assert.DoesNotContain(pattern, Fold(question.Groups[1].Value));
        Assert.DoesNotContain("Wait+Screen", ReadTape("wip-help-ai"));
    }

    /// <summary>
    /// An empty <c>sync:</c> is not a no-op: it turns sync on with its defaults. The init take
    /// therefore asks for the keys it wants by name, and llm-take.sh verify fails unless the
    /// saved wip.yml has exactly those, so a demo never saves more than the request asked for.
    /// </summary>
    [Fact]
    public void InitAiTakeSavesOnlyWhatItsRequestAsksFor()
    {
        const string requested = """
            version: 1
            mode: container
            container: app
            dependencies:
              app:
                image: node:20
            """;
        var path = Path.Combine(Path.GetTempPath(), "wip.yml");
        Assert.Null(new Config(YamlLoader.LoadText(requested, allowAliases: false, path), path).Sync);
        Assert.NotNull(new Config(YamlLoader.LoadText(requested + "\nsync: {}\n", allowAliases: false, path), path).Sync);

        var tape = ReadTape("wip-init-ai");
        var request = Regex.Match(tape, @"^Type@\S+ ""(One dependency named app:.*)""$", RegexOptions.Multiline);
        Assert.True(request.Success, "docs/tapes/wip-init-ai.tape types no init request");
        Assert.EndsWith("Use only the keys version, mode, container and dependencies.", request.Groups[1].Value);
        var keys = Regex.Match(ReadFile(Path.Combine(TapesDirectory, "llm-take.sh")), "^init_keys='([^']+)'$", RegexOptions.Multiline);
        Assert.True(keys.Success, "docs/tapes/llm-take.sh does not check the saved keys");
        Assert.Equal("container dependencies mode version", keys.Groups[1].Value);
        // A wip that exits with an error ends the wait instead of holding the take for it.
        Assert.Contains(@"Wait+Line@330s /Save this wip\.yml\? \[y\/N\]|^container\$\s*$/", tape);
        // verify compares the file as wip config prints it, not the saved text.
        Assert.Contains("in_llm wip --config /work/demo-app/wip.yml config", ReadFile(Path.Combine(TapesDirectory, "llm-take.sh")));
    }

    private const string InitRequested = """
        version: 1
        mode: container
        container: app
        dependencies:
          app:
            image: node:20
            workdir: /app
            volumes:
              - .:/app
            command: npm start
            ports:
              - 3000:3000

        """;

    /// <summary>What the init take's request allows: any YAML quoting, key order or flow style.</summary>
    public static IEnumerable<object[]> InitAcceptedCases =>
    [
        ["plain", InitRequested],
        ["double quoted", """
            "version": 1
            mode: "container"
            container: "app"
            dependencies:
              "app":
                image: "node:20"
                workdir: "/app"
                volumes: [".:/app"]
                command: "npm start"
                ports: ["3000:3000"]
            """],
        ["plain flow lists", InitRequested
            .Replace("    volumes:\n      - .:/app", "    volumes: [.:/app]")
            .Replace("    ports:\n      - 3000:3000", "    ports: [3000:3000]")],
        ["single quoted, reordered", """
            # generated
            version: 1
            mode: 'container'
            container: 'app'
            dependencies:
              app:
                command: 'npm start'
                ports:
                - '3000:3000'
                image: 'node:20'
                volumes:
                - '.:/app'
                workdir: '/app'
            """],
    ];

    /// <summary>What it does not: extra keys however quoted, near-miss values, more dependencies.</summary>
    public static IEnumerable<object[]> InitRejectedCases =>
    [
        ["single-quoted sync key", InitRequested + "'sync': {}\n"],
        ["double-quoted sync key", InitRequested + "\"sync\": {}\n"],
        ["spaced sync key", InitRequested + "sync : {}\n"],
        ["longer host port", InitRequested.Replace("- 3000:3000", "- 13000:3000")],
        ["second port", InitRequested.Replace("- 3000:3000", "- 3000:3000\n      - 9229:9229")],
        ["other image", InitRequested.Replace("node:20", "node:20-alpine")],
        ["longer command", InitRequested.Replace("npm start", "npm start --watch")],
        ["extra dependency", InitRequested + "  redis:\n    image: redis:7\n"],
        ["extra dependency key", InitRequested.Replace("    image: node:20", "    image: node:20\n    restart: always")],
        // Config keeps unknown keys, and only the list field ports publishes a port.
        ["ports[] scalar key", InitRequested.Replace("    ports:\n      - 3000:3000", "    ports[]: 3000:3000")],
        ["ports scalar", InitRequested.Replace("    ports:\n      - 3000:3000", "    ports: 3000:3000")],
    ];

    /// <summary>
    /// llm-take.sh's init check, run on the saved text and what wip config prints for it
    /// (Config.ToMapping through YamlWriter, as CliContext.ShowConfig does).
    /// </summary>
    [Theory]
    [MemberData(nameof(InitAcceptedCases))]
    public void InitAiCheckAcceptsTheRequestedConfig(string name, string saved) =>
        Assert.True(RunInitCheck(saved) == 0, $"the init check rejects the {name} case");

    [Theory]
    [MemberData(nameof(InitRejectedCases))]
    public void InitAiCheckRejectsWhatTheRequestDoesNotAskFor(string name, string saved) =>
        Assert.True(RunInitCheck(saved) == 1, $"the init check does not reject the {name} case");

    private static int RunInitCheck(string saved)
    {
        Assert.SkipWhen(OperatingSystem.IsWindows(), "The check runs llm-take.sh with bash");
        var directory = Directory.CreateTempSubdirectory("wip-init-check-");
        try
        {
            var savedPath = Path.Combine(directory.FullName, "wip.yml");
            File.WriteAllText(savedPath, saved);
            var config = new Config(YamlLoader.LoadText(saved, allowAliases: false, savedPath), savedPath);
            var effectivePath = Path.Combine(directory.FullName, "effective.yml");
            File.WriteAllText(effectivePath, YamlWriter.Dump(config.ToMapping()));

            var start = new System.Diagnostics.ProcessStartInfo("bash")
            {
                RedirectStandardOutput = true,
                RedirectStandardError = true,
            };
            foreach (var argument in new[] { Path.Combine(TapesDirectory, "llm-take.sh"), "check-init", savedPath, effectivePath })
            {
                start.ArgumentList.Add(argument);
            }
            using var process = System.Diagnostics.Process.Start(start)!;
            var stdout = process.StandardOutput.ReadToEndAsync(TestContext.Current.CancellationToken);
            var stderr = process.StandardError.ReadToEndAsync(TestContext.Current.CancellationToken);
            process.WaitForExit();
            _ = stdout.Result;
            _ = stderr.Result;
            return process.ExitCode;
        }
        finally
        {
            directory.Delete(recursive: true);
        }
    }

    /// <summary>
    /// When the runner is lost, the workflow never uploads the take logs. It copies them into
    /// the live job log while they are written, so what happened before stays readable.
    /// </summary>
    [Fact]
    public void RecordingWorkflowStreamsTheTakeLogsToTheJobLog()
    {
        var workflow = ReadFile(Path.Combine(TapesDirectory, "..", "..", ".github", "workflows", "record-tapes.yml"));
        Assert.Contains("tail -c \"+${2:-1}\" -F \"$1\"", workflow);
        // Model output in the logs must not run as workflow commands.
        Assert.Contains("::stop-commands::%s", workflow);
        Assert.Contains("printf '\\n::%s::\\n' \"$follow_token\"", workflow);
        Assert.Matches(
            @"follow_log ""\$prepare_log""\s+timeout [^\n]*\n[^\n]*> ""\$prepare_log"" 2>&1 \|\| status=\$\?\s+stop_follow",
            workflow);
        // VHS runs in the background so its start can be watched; its log is streamed until it ends.
        Assert.Matches(
            @"follow_log ""\$vhs_log""\s+timeout [^\n]*\n[^\n]*> ""\$vhs_log"" 2>&1 &\n(?:[^\n]*\n)*?\s+wait ""\$pid"" \|\| status=\$\?\n(?:[^\n]*\n)*?\s+stop_follow\n\s+\}",
            workflow);
        // What the local AI takes' verify and cleanup write is streamed too.
        Assert.Matches(
            @"follow_log ""\$vhs_log"" [^\n]*\n\s+timeout [^\n]*\n[^\n]*llm-take\.sh verify ""\$slug"" >> ""\$vhs_log"" 2>&1 \|\| verify_status=\$\?\n(?:\s+#[^\n]*\n)?\s+if \(\( verify_status == 124 [^\n]*\n[^\n]*\n[^\n]*>> ""\$vhs_log""\n\s+fi\n\s+stop_follow",
            workflow);
        Assert.Matches(
            @"follow_log llm-cleanup\.log ""\$from""\s+timeout [^\n]*\n[^\n]*llm-take\.sh cleanup \|\| cleanup_status=\$\?\n(?:\s+#[^\n]*\n)?\s+if \(\( cleanup_status == 124 [^\n]*\n[^\n]*>> llm-cleanup\.log\n\s+fi\n\s+stop_follow",
            workflow);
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
        // The visible command's output goes to /tmp/take.out for llm-take.sh verify.
        Assert.All(inside, line => Assert.Contains(" 2>&1 | tee /tmp/take.out", line.Value));
        // llm-take.sh verify reads wip's exit status from the image's timeout, which writes it
        // as the command ends: a y typed into the shell after an early exit cannot replace it,
        // and a timeout shows as 124.
        var dockerfile = ReadFile(Path.Combine(TapesDirectory, "llm.Dockerfile"));
        Assert.Contains("'/usr/bin/timeout \"$@\"' 'status=$?'", dockerfile);
        Assert.Contains("'echo \"$status\" > /tmp/take.status' 'exit \"$status\"' > /usr/local/bin/timeout", dockerfile);
        Assert.Contains("[ \"$(command -v timeout)\" = /usr/local/bin/timeout ]", dockerfile);
        Assert.Contains("status=$(in_llm cat /tmp/take.status", ReadFile(Path.Combine(TapesDirectory, "llm-take.sh")));
        var hide = tape.LastIndexOf("\nHide\n", StringComparison.Ordinal);
        Assert.True(hide >= 0, $"docs/tapes/{slug}.tape has no hidden teardown");
        Assert.DoesNotMatch(@"(?m)^Type.*/tmp/take\.status", tape[hide..]);
    }

    /// <summary>
    /// Cleanup checks the gateway and the networks by their full backend names through
    /// wslc-present.ps1, which reads the JSON forms wip's own parsing accepts.
    /// </summary>
    [Fact]
    public void LocalAiCleanupChecksBackendResourcesByTheirJson()
    {
        var takeScript = ReadFile(Path.Combine(TapesDirectory, "llm-take.sh"));
        Assert.DoesNotContain("wslc network list", takeScript);
        Assert.DoesNotContain("wslc list", takeScript);
        foreach (var resource in new[]
        {
            "network llm-internal:network:wip-n-$(hash40 \"$namespace:network:llm-internal\")",
            "network llm-egress:network:wip-n-$(hash40 \"$namespace:network:llm-egress\")",
            "uplink of llm-egress:network:wip-n-$(hash40 \"$namespace:uplink:llm-egress\")",
            "gateway of llm-egress:container:wip-g-$(hash40 \"$namespace:gateway:llm-egress\")",
        })
        {
            Assert.Contains(resource, takeScript);
        }
        Assert.Contains("-File docs/tapes/wslc-present.ps1", takeScript);
        // One slow wslc or PowerShell start must not fail the cleanup: every check goes through
        // check_bounded, which tries a timed-out check again inside the workflow's limit.
        Assert.DoesNotMatch(@"(?<![-\w])timeout 30 ", takeScript);
        Assert.Equal(3, Regex.Matches(takeScript, @"\bcheck_bounded (wip|powershell) ").Count);
        Assert.Contains("check_deadline=$(( ${LLM_CLEANUP_TIMEOUT_SECONDS:-600} - 20 ))", takeScript);
        Assert.Contains("(( status == 124 )) || break", takeScript);

        var helper = ReadFile(Path.Combine(TapesDirectory, "wslc-present.ps1"));
        Assert.Contains("wslc list --all --filter \"name=$Name\" --format json", helper);
        Assert.Contains("wslc network list --format json", helper);
        // EgressGateway.Names: Name wins, else Names as a comma list or an array, without "/".
        Assert.Contains("$single = Get-Property $Record 'Name'", helper);
        Assert.Contains("$names -split ','", helper);
        Assert.Contains("TrimStart('/')", helper);
        // EgressGateway.State: a word, a number (4: deleted), or an object with Status.
        Assert.Contains("4 { return 'deleted' }", helper);
        Assert.Contains("Get-Property $state 'Status'", helper);
    }

    /// <summary>
    /// The recording step's limits must leave the job time for the steps before it and the
    /// artifact upload, or a hung take cancels the job and both are lost.
    /// </summary>
    [Fact]
    public void RecordingLimitsFitInsideTheJobTimeout()
    {
        var workflow = ReadFile(Path.Combine(TapesDirectory, "..", "..", ".github", "workflows", "record-tapes.yml"));
        var timeout = Regex.Match(workflow, @"^    timeout-minutes: (\d+)$", RegexOptions.Multiline);
        Assert.True(timeout.Success, "record-tapes.yml sets no job timeout");
        // Diagnostics before the budget starts (about 8 minutes), then a local AI take started
        // just before the budget ends, whose VHS hangs at its start on every attempt but the
        // last, with the 60 + 20 seconds of kill-after margins and 30 per hung start.
        var recording = 8 * 60 + WorkflowSetting(workflow, "RECORD_BUDGET_SECONDS")
            + WorkflowSetting(workflow, "PREPARE_TIMEOUT_SECONDS")
            + WorkflowSetting(workflow, "TAKE_TIMEOUT_SECONDS")
            + ((WorkflowSetting(workflow, "VHS_START_ATTEMPTS") - 1)
                * (WorkflowSetting(workflow, "VHS_START_TIMEOUT_SECONDS") + 30))
            + WorkflowSetting(workflow, "LLM_VERIFY_TIMEOUT_SECONDS")
            + WorkflowSetting(workflow, "LLM_CLEANUP_TIMEOUT_SECONDS") + 80;
        // At least 20 minutes for checkout, the .NET setup, restore, both publishes, WSLC,
        // the recording tools and the upload.
        Assert.True(
            recording + 20 * 60 <= int.Parse(timeout.Groups[1].Value, System.Globalization.CultureInfo.InvariantCulture) * 60,
            $"the recording step can run {recording / 60} minutes, too close to the job timeout");
    }

    /// <summary>
    /// VHS sometimes never gets its browser going: the log stops after the Set lines until the
    /// take's limit. Such a take is stopped early and run again, without a new preparation and
    /// without the failure handling (relay stop, local AI cleanup) that must run once per take.
    /// </summary>
    [Fact]
    public void RecordingWorkflowRetriesATakeWhoseVhsStartHangs()
    {
        var workflow = ReadFile(Path.Combine(TapesDirectory, "..", "..", ".github", "workflows", "record-tapes.yml"));
        var start = WorkflowSetting(workflow, "VHS_START_TIMEOUT_SECONDS");
        Assert.InRange(start, 60, WorkflowSetting(workflow, "TAKE_TIMEOUT_SECONDS") / 2);
        Assert.InRange(WorkflowSetting(workflow, "VHS_START_ATTEMPTS"), 2, 3);

        // Only what VHS prints before its browser is up counts as not started; the first tape
        // command after the settings (Hide in every tape) counts as started.
        var pattern = Regex.Match(workflow, @"grep -qvE \$'(.+)' ""\$vhs_log""");
        Assert.True(pattern.Success, "record-tapes.yml does not read the VHS log for a start");
        var header = new Regex(pattern.Groups[1].Value);
        foreach (var line in new[] { "File: docs/tapes/wip-help-ai.tape", "Output .gif docs/tapes/wip-help-ai.gif", "Require wip", "Set Shell powershell", "Set TypingSpeed 60ms", "", "Set Padding 20\r" })
        {
            Assert.Matches(header, line);
        }

        foreach (var line in new[] { "Hide ", "Type echo probe", "ttyd.exe processes left: 0" })
        {
            Assert.DoesNotMatch(header, line);
        }

        foreach (var slug in Slugs)
        {
            var first = Regex.Match(ReadTape(slug), @"^(?!#|Output |Require |Set |Env )(\S+)", RegexOptions.Multiline);
            Assert.True(first.Success, $"docs/tapes/{slug}.tape has no command");
            Assert.DoesNotMatch(header, first.Value);
        }

        // The retry loop reruns only VHS: preparation, relay stop and local AI cleanup stay
        // outside it, so cleanup still runs exactly once per take.
        var loop = Regex.Match(
            workflow,
            @"\n\s+run_take_vhs\n\s+while \(\( take_start_hung && attempt < VHS_START_ATTEMPTS \)\); do\n(?<body>(?:[^\n]*\n)*?)\s+done\n");
        Assert.True(loop.Success, "record-tapes.yml does not rerun a take whose VHS start hung");
        Assert.Contains("mv \"$vhs_log\" \"$artifact/logs/$slug.vhs.start-hang-$attempt.log\"", loop.Groups["body"].Value);
        Assert.Contains("run_take_vhs", loop.Groups["body"].Value);
        Assert.DoesNotContain("prepare.sh", loop.Groups["body"].Value);
        Assert.DoesNotContain("finish_llm_take", loop.Groups["body"].Value);
        Assert.DoesNotContain("relay-take.ps1", loop.Groups["body"].Value);
        var run = Function(workflow, "run_take_vhs");
        Assert.DoesNotContain("finish_llm_take", run);
        // The hung VHS, its ttyd and browser are stopped before the next attempt, and what
        // was left is recorded first.
        Assert.True(
            run.IndexOf("left=$(log_take_processes)", StringComparison.Ordinal)
                < run.IndexOf("stop_take_processes", StringComparison.Ordinal),
            "run_take_vhs stops the hung take's processes before recording them");
        Assert.Contains("(( SECONDS - started >= VHS_START_TIMEOUT_SECONDS ))", run);
        Assert.Contains("failures+=(\"$slug (vhs start hung)\")", workflow);
    }

    private static int WorkflowSetting(string workflow, string name)
    {
        var match = Regex.Match(workflow, $@"^\s+{name}: '(\d+)'$", RegexOptions.Multiline);
        Assert.True(match.Success, $"record-tapes.yml sets no {name}");
        return int.Parse(match.Groups[1].Value, System.Globalization.CultureInfo.InvariantCulture);
    }

    private static string Function(string workflow, string name)
    {
        var match = Regex.Match(workflow, $@"\n(\s+){name}\(\) \{{\n(?:[^\n]*\n)*?\1\}}\n");
        Assert.True(match.Success, $"record-tapes.yml defines no {name}");
        return match.Value;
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
