using System.CommandLine;
using Wip.Ai;
using Wip.Cli;
using Wip.Configuration;
using Wip.Diagnostics;
using Wip.Execution;
using Wip.Platform;
using static Wip.Tests.AiCliProviderTests;

namespace Wip.Tests;

/// <summary>
/// <c>help --ai</c>, <c>init --ai</c> and <c>doctor</c> with <c>--ai-provider claude|codex</c>:
/// option checks, the per-run <c>--allow-remote-ai</c> requirement, and both commands end to end
/// against a fake CLI. The wiki manual is replaced by a stub, so nothing reaches the network.
/// </summary>
[Collection(ConsoleStateCollection.Name)]
public class AiCliCommandTests
{
    private const string ValidYaml = """
        version: 1
        mode: container
        container: app
        dependencies:
          app:
            image: ruby:3.4
        """;

    [Theory]
    [InlineData("help", "--ai-provider", "claude")]
    [InlineData("init", "--ai-provider", "codex")]
    public void AiProviderRequiresAi(params string[] args)
    {
        var exception = Assert.Throws<WipException>(() => Invoke(args));
        Assert.Equal("--ai-provider requires --ai", exception.Message);
    }

    [Theory]
    [InlineData("claude")]
    [InlineData("codex")]
    public void ACliProviderNeedsAllowRemoteAiOnEveryRun(string provider)
    {
        var exception = Assert.Throws<WipException>(() =>
            Invoke("help", "--ai", "--ai-provider", provider, "how do I sync"));

        Assert.Contains("--allow-remote-ai", exception.Message);
        Assert.Contains("every run", exception.Message);
    }

    [Fact]
    public void UrlIsRefusedWithACliProvider()
    {
        var exception = Assert.Throws<WipException>(() => Invoke(
            "help", "--ai", "--ai-provider", "codex", "--url", "http://localhost:1", "--allow-remote-ai", "q"));

        Assert.Contains("--url applies only to the openai-compatible AI provider", exception.Message);
    }

    [Fact]
    public void AnUnknownProviderIsRefused()
    {
        var exception = Assert.Throws<WipException>(() => Invoke("help", "--ai", "--ai-provider", "gemini", "q"));
        Assert.Contains("Unknown AI provider", exception.Message);
    }

    [Fact]
    public void TheNewOptionIsOnEveryAiCommand()
    {
        var root = Program.BuildRoot();
        foreach (var name in new[] { "init", "help", "doctor" })
        {
            var command = root.Subcommands.Single(subcommand => subcommand.Name == name);
            var option = command.Options.Single(option => option.Name == "--ai-provider");
            Assert.Contains("claude", option.Description);
            Assert.Contains("codex", option.Description);
        }

        Assert.Empty(root.Parse(["help", "--ai", "--ai-provider", "claude", "--allow-remote-ai", "q"]).Errors);
        Assert.Empty(root.Parse(["init", "--ai", "--ai-provider", "codex", "--allow-remote-ai"]).Errors);
        Assert.Empty(root.Parse(["doctor", "--ai-provider", "claude"]).Errors);
    }

    [Fact]
    public void HelpAiAnswersThroughTheCli()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess);
        var context = ContextFor(fake, configPath: null);

        var (exitCode, stdout, stderr) = Capture(() => context.HelpAi(
            null, ["how", "do", "I", "sync?"], allowRemoteAi: true, aiProvider: "claude"));

        Assert.Equal(0, exitCode);
        Assert.Equal("the answer", stdout.Trim());
        Assert.Contains("AI destination: Anthropic", stderr);
        Assert.Contains("Files to send: none", stderr);
        var prompt = File.ReadAllText(fake.Record("stdin"));
        Assert.Contains("how do I sync?", prompt);
        Assert.Contains("stub manual page", prompt);
    }

    [Fact]
    public void HelpAiRefusesTheShippedGateBeforeSendingAnything()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess);
        var context = new CliContext(new CliOptions(null, null, false, null, false))
        {
            CliAiProviderFactory = _ => new ClaudeCodeProvider(
                environment: fake.Environment, resolveExecutable: fake.Resolve, configurationExists: _ => false)
            {
                CleanDirectoryRoot = fake.Root,
            },
            ManualResolver = (_, _) => ("", "stub"),
        };

        var exception = Assert.Throws<WipException>(() => Capture(() => context.HelpAi(
            null, ["q"], allowRemoteAi: true, aiProvider: "claude")));

        Assert.Contains("confirmed: none yet", exception.Message);
        Assert.False(File.Exists(fake.Record("stdin")));
    }

    [Fact]
    public void InitAiSavesAValidatedCandidateOnYes()
    {
        SkipOnWindows();
        using var fake = new FakeCli("codex", CodexOutput(ValidYaml));
        using var project = new TemporaryDirectory();
        File.WriteAllText(Path.Combine(project.Path, "Gemfile"), "source 'https://rubygems.org'\n");
        var path = Path.Combine(project.Path, "wip.yml");

        var (exitCode, stdout, stderr) = Capture(
            () => ContextFor(fake, path).Init(false, null, ai: true, allowRemoteAi: true, aiProvider: "codex"),
            input: "Run Rails\n\ny\n");

        Assert.Equal(0, exitCode);
        Assert.Contains("AI destination: OpenAI", stderr);
        Assert.Contains("  - Gemfile", stderr);
        Assert.Contains("mode: container", stdout);
        Assert.Equal("container", new ConfigLoader(path: path).Load().Mode);
        Assert.Contains("User request:\nRun Rails", File.ReadAllText(fake.Record("stdin")).ReplaceLineEndings("\n"));
    }

    [Fact]
    public void InitAiDoesNotSaveWithoutYes()
    {
        SkipOnWindows();
        using var fake = new FakeCli("codex", CodexOutput(ValidYaml));
        using var project = new TemporaryDirectory();
        var path = Path.Combine(project.Path, "wip.yml");

        var (exitCode, _, _) = Capture(
            () => ContextFor(fake, path).Init(false, null, ai: true, allowRemoteAi: true, aiProvider: "codex"),
            input: "Run Rails\n\nn\n");

        Assert.Equal(0, exitCode);
        Assert.False(File.Exists(path));
    }

    [Theory]
    [InlineData("version: 1\nmode: container\ncontainer: [app]\n")]
    [InlineData("base: &b\n  image: x\nversion: 1\ncontainer: app\ndependencies:\n  app: *b\n")]
    [InlineData("version: 1\nmode: compose-native\ncompose:\n  service: ''\n")]
    public void InitAiLeavesTheExistingFileAloneWhenTheCandidateIsInvalid(string candidate)
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeOutput(candidate));
        using var project = new TemporaryDirectory();
        var path = Path.Combine(project.Path, "wip.yml");
        File.WriteAllText(path, ValidYaml);

        Assert.ThrowsAny<WipException>(() => Capture(
            () => ContextFor(fake, path).Init(false, null, ai: true, allowRemoteAi: true, aiProvider: "claude"),
            input: "Change it\n\ny\n"));

        Assert.Equal(ValidYaml, File.ReadAllText(path));
    }

    [Fact]
    public void InitAiRefusesAnOversizedExistingFileWithoutSendingIt()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeOutput(ValidYaml));
        using var project = new TemporaryDirectory();
        var path = Path.Combine(project.Path, "wip.yml");
        var large = ValidYaml + "\n#" + new string('x', ProjectAnalyzer.MaxFileCharacters) + "\n";
        File.WriteAllText(path, large);

        var exception = Assert.Throws<WipException>(() => Capture(
            () => ContextFor(fake, path).Init(false, null, ai: true, allowRemoteAi: true, aiProvider: "claude"),
            input: "Change it\n\ny\n"));

        Assert.Contains("nothing was sent", exception.Message);
        Assert.False(File.Exists(fake.Record("stdin")));
        Assert.Equal(large, File.ReadAllText(path));
    }

    [Fact]
    public void InitAiDoesNotSaveWhenTheCliFails()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeOutput(ValidYaml), exitCode: 1);
        using var project = new TemporaryDirectory();
        var path = Path.Combine(project.Path, "wip.yml");

        Assert.Throws<WipException>(() => Capture(
            () => ContextFor(fake, path).Init(false, null, ai: true, allowRemoteAi: true, aiProvider: "claude"),
            input: "Run Rails\n\ny\n"));

        Assert.False(File.Exists(path));
    }

    // ---- doctor ----

    [Fact]
    public void DoctorReportsAFoundCliAsUnavailableWhileNoVersionIsConfirmed()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess);
        using var project = new TemporaryDirectory();

        var result = AiResult(DoctorFor(project, _ => new ClaudeCodeProvider(
            resolveExecutable: fake.Resolve, configurationExists: _ => false)
        {
            CleanDirectoryRoot = fake.Root,
        }).Call(aiProvider: AiProviderKind.Claude));

        Assert.Equal(Doctor.Level.Warn, result.Level);
        Assert.Contains(fake.Executable, result.Message);
        Assert.Contains("unavailable", result.Message);
        Assert.False(File.Exists(fake.Record("version-ran")), "doctor only looks for the executable");
    }

    [Fact]
    public void DoctorReportsAFoundCliAsOkWithoutCheckingTheSignIn()
    {
        SkipOnWindows();
        using var fake = new FakeCli("codex", CodexSuccess);
        using var project = new TemporaryDirectory();

        var result = AiResult(DoctorFor(project, _ => fake.Codex()).Call(aiProvider: AiProviderKind.Codex));

        Assert.Equal(Doctor.Level.Ok, result.Level);
        Assert.Contains("sign-in not checked", result.Message);
        Assert.False(File.Exists(fake.Record("version-ran")));
        Assert.False(File.Exists(fake.Record("argv")));
    }

    [Fact]
    public void DoctorWarnsWhenTheCliIsMissing()
    {
        using var project = new TemporaryDirectory();

        var result = AiResult(DoctorFor(project, _ => new CodexProvider(resolveExecutable: _ => null))
            .Call(aiProvider: AiProviderKind.Codex));

        Assert.Equal(Doctor.Level.Warn, result.Level);
        Assert.Contains("codex login", result.Message);
        Assert.DoesNotContain("\n", result.Message);
    }

    [Fact]
    public void DoctorWarnsAboutManagedConfigurationWithoutStartingTheCli()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess);
        using var project = new TemporaryDirectory();
        var provider = new ClaudeCodeProvider(
            new HashSet<string> { FakeVersion }, fake.Environment, fake.Resolve, _ => true);

        var result = AiResult(DoctorFor(project, _ => provider).Call(aiProvider: AiProviderKind.Claude));

        Assert.Equal(Doctor.Level.Warn, result.Level);
        Assert.Contains("administrator-managed configuration", result.Message);
        Assert.False(File.Exists(fake.Record("version-ran")));
    }

    /// <summary>An unknown WIP_AI_PROVIDER is one warning; every other check still runs.</summary>
    [Fact]
    public void DoctorReportsAnUnknownEnvironmentProviderAndRunsTheOtherChecks()
    {
        using var project = new TemporaryDirectory();
        var context = new CliContext(new CliOptions(null, null, false, null, false))
        {
            AiProviderFromEnvironment = () => "Claude",
            CliAiProviderFactory = _ => throw new InvalidOperationException("no CLI check expected"),
            DoctorFactory = () => OfflineDoctor(project),
        };

        var (_, stdout, _) = Capture(() => context.Doctor());

        Assert.Contains("[WARN] Unknown AI provider 'Claude' from WIP_AI_PROVIDER", stdout);
        Assert.Contains("Git", stdout);
        Assert.Contains("Architecture", stdout);
    }

    [Fact]
    public void DoctorStillRefusesAnUnknownProviderOption()
    {
        var context = new CliContext(new CliOptions(null, null, false, null, false));

        var exception = Assert.Throws<WipException>(() => context.Doctor(null, "gemini"));

        Assert.Contains("Unknown AI provider", exception.Message);
    }

    /// <summary>One rule for help, init and doctor: an explicit --url without --ai-provider
    /// selects the openai-compatible server whatever WIP_AI_PROVIDER says.</summary>
    [Fact]
    public void UrlWithoutAProviderSelectsTheServerWhateverTheEnvironmentSays()
    {
        using var project = new TemporaryDirectory();
        var context = new CliContext(new CliOptions(null, null, false, null, false))
        {
            AiProviderFromEnvironment = () => "claude",
            CliAiProviderFactory = _ => throw new InvalidOperationException("the CLI provider must not be used"),
            AiServerAvailable = (_, _) => false,
            DoctorFactory = () => OfflineDoctor(project),
        };

        var help = Assert.Throws<WipException>(() => Capture(() => context.HelpAi("http://localhost:1", ["q"])));
        Assert.DoesNotContain("--url applies only", help.Message);
        Assert.Contains("localhost:1", help.Message);

        var (_, stdout, _) = Capture(() => context.Doctor("http://localhost:1"));
        Assert.Contains("localhost:1", stdout);
    }

    /// <summary>Ctrl-C reaches the CLI too; if it exits first, its failure still means 130.</summary>
    [Fact]
    public void AFailureAfterCtrlCExitsWith130()
    {
        using var cancellation = new CancellationTokenSource();
        cancellation.Cancel();

        var stderr = new StringWriter();
        var exit = Assert.Throws<ExitException>(() => Capture(() =>
        {
            Console.SetError(stderr);
            return CliContext.ExitOnInterrupt<int>(
                cancellation, _ => throw new WipException("Claude Code exited with code 130 without an answer"));
        }));

        Assert.Equal(130, exit.Code);

        // Shared by help, which never saves anything, and init.
        Assert.Contains("interrupted", stderr.ToString());
        Assert.DoesNotContain("saved", stderr.ToString());
    }

    /// <summary>A model's text cannot drive the terminal: escape sequences are shown escaped,
    /// and newlines and tabs are kept.</summary>
    [Fact]
    public void AiTextReachesTheTerminalWithItsControlCharactersEscaped()
    {
        const string text = "line one\r\n\tline two\u001b]52;c;cGF5bG9hZA==\u0007\u001b[2A\u202e";

        var output = new StringWriter { NewLine = "\n" };
        CliContext.WriteAiText(output, text);

        Assert.Equal(
            "line one\n\tline two\\u001b]52;c;cGF5bG9hZA==\\u0007\\u001b[2A\\u202e\n", output.ToString());
    }

    /// <summary>The answer printed by help --ai goes through the same escaping.</summary>
    [Fact]
    public void HelpAiEscapesTheAnswer()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeOutput("answer\u001b[2Jcleared"));
        var context = ContextFor(fake, null);

        var (exitCode, stdout, _) = Capture(() => context.HelpAi(
            null, ["how?"], allowRemoteAi: true, aiProvider: "claude"));

        Assert.Equal(0, exitCode);
        Assert.DoesNotContain("\u001b", stdout);
        Assert.Contains("answer\\u001b[2Jcleared", stdout);
    }

    [Fact]
    public void AFailureWithoutCtrlCIsReportedAsItIs()
    {
        using var cancellation = new CancellationTokenSource();

        var exception = Assert.Throws<WipException>(() => CliContext.ExitOnInterrupt<int>(
            cancellation, _ => throw new WipException("exited with code 1")));

        Assert.Equal("exited with code 1", exception.Message);
    }

    [Fact]
    public void DoctorRefusesUrlWithACliProvider()
    {
        var context = new CliContext(new CliOptions(null, null, false, null, false));

        var exception = Assert.Throws<WipException>(() => context.Doctor("http://localhost:1", "claude"));

        Assert.Contains("--url applies only", exception.Message);
    }

    private static Doctor.Result AiResult(IReadOnlyList<Doctor.Result> results) =>
        Assert.Single(results, result => result.Message.Contains("CLI") || result.Message.Contains("AI provider"));

    private static Doctor DoctorFor(TemporaryDirectory project, Func<AiProviderKind, CliAiProvider> provider) => new(
        new ConfigLoader(project.Path), new FakeEnvironment(), new CommandResolver([]),
        aiAvailable: _ => throw new InvalidOperationException("the server check must not run"),
        cliProvider: provider);

    /// <summary>A doctor that touches neither the machine's tools nor its network: a fake
    /// environment, no executables found and no AI server listening.</summary>
    private static Doctor OfflineDoctor(TemporaryDirectory project) => new(
        new ConfigLoader(project.Path), new FakeEnvironment(), new CommandResolver([]), new CommandResolver([]),
        aiAvailable: _ => false,
        aiDiscoverModel: _ => throw new InvalidOperationException("no server to ask"),
        cliProvider: _ => throw new InvalidOperationException("no CLI check expected"));

    private static CliContext ContextFor(FakeCli fake, string? configPath) =>
        new(new CliOptions(configPath, null, false, null, false))
        {
            CliAiProviderFactory = kind => kind == AiProviderKind.Claude ? fake.Claude() : fake.Codex(),
            ManualResolver = (_, _) => ("### Stub\nstub manual page", "stub"),
        };

    private static string ClaudeOutput(string answer) =>
        "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"num_turns\":1,\"permission_denials\":[],\"result\":\"" +
        System.Text.Json.JsonEncodedText.Encode(answer) + "\"}";

    private static string CodexOutput(string answer) =>
        "{\"type\":\"turn.started\"}\n" +
        "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"" +
        System.Text.Json.JsonEncodedText.Encode(answer) + "\"}}\n" +
        "{\"type\":\"turn.completed\"}\n";

    private static int Invoke(params string[] args) =>
        Program.BuildRoot().Parse(args).Invoke(new InvocationConfiguration { EnableDefaultExceptionHandler = false });

    private static (int ExitCode, string Stdout, string Stderr) Capture(Func<int> action, string input = "")
    {
        var originalIn = Console.In;
        var originalOut = Console.Out;
        var originalError = Console.Error;
        var stdout = new StringWriter();
        var stderr = new StringWriter();
        Console.SetIn(new StringReader(input));
        Console.SetOut(stdout);
        Console.SetError(stderr);
        try
        {
            return (action(), stdout.ToString(), stderr.ToString());
        }
        finally
        {
            Console.SetIn(originalIn);
            Console.SetOut(originalOut);
            Console.SetError(originalError);
        }
    }

    private sealed class FakeEnvironment : IEnvironment
    {
        public bool IsInteractive => false;
        public bool IsWsl2 => true;
        public string Architecture => "linux/amd64";
    }
}
