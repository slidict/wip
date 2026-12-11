using System.Text;
using Wip.Ai;

namespace Wip.Tests;

/// <summary>
/// The Claude Code and Codex providers: selection, the fixed argv, the child's environment and
/// working directory, the confirmed-version gate, output checks and process handling. Every
/// process test runs a fake CLI, a small /bin/sh script, so no real CLI or model is involved;
/// those tests are skipped on Windows, where a fake would have to be a native .exe.
/// </summary>
public class AiCliProviderTests
{
    internal const string FakeVersion = "9.9.9";

    internal static readonly string[] ExpectedClaudeArgv =
    [
        "-p", "--input-format", "text", "--output-format", "json",
        "--safe-mode", "--restricted", "--disable-slash-commands", "--no-chrome",
        "--no-session-persistence", "--permission-mode", "dontAsk",
        "--permission-prompts", "none", "--strict-mcp-config",
        "--mcp-config", "{\"mcpServers\":{}}", "--disallowedTools", "mcp__*",
        "--tools", "",
    ];

    internal static readonly string[] ExpectedCodexArgv =
    [
        "exec", "--sandbox", "read-only", "--skip-git-repo-check",
        "--ignore-user-config", "--ignore-rules", "--ephemeral", "--json", "--color", "never",
        "-c", "approval_policy=\"never\"", "-c", "web_search=\"disabled\"",
        "-c", "mcp_servers={}", "-c", "tools.experimental_request_user_input.enabled=false",
        "-c", "tools.update_plan.enabled=false",
        "--disable", "shell_tool", "--disable", "shell_snapshot",
        "--disable", "apps", "--disable", "plugins", "--disable", "hooks",
        "--disable", "multi_agent", "--disable", "memories",
        "--disable", "request_permissions_tool", "-",
    ];

    internal const string ClaudeSuccess =
        """{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"the answer","permission_denials":[]}""";

    internal const string CodexSuccess = """
        {"type":"thread.started","thread_id":"t"}
        {"type":"turn.started"}
        {"type":"item.completed","item":{"id":"0","type":"reasoning","text":"thinking"}}
        {"type":"item.completed","item":{"id":"1","type":"agent_message","text":"draft"}}
        {"type":"item.completed","item":{"id":"2","type":"agent_message","text":"the answer"}}
        {"type":"turn.completed","usage":{}}
        """;

    // ---- selection ----

    [Fact]
    public void SelectionPrefersTheOptionThenTheEnvironmentThenTheDefault()
    {
        Assert.Equal(AiProviderKind.Codex, AiProviderSelection.Resolve("codex", "claude"));
        Assert.Equal(AiProviderKind.Claude, AiProviderSelection.Resolve(null, "claude"));
        Assert.Equal(AiProviderKind.OpenAiCompatible, AiProviderSelection.Resolve("openai-compatible", "claude"));
        Assert.Equal(AiProviderKind.OpenAiCompatible, AiProviderSelection.Resolve(null, null));
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    public void AnEmptyEnvironmentValueCountsAsUnset(string value) =>
        Assert.Equal(AiProviderKind.OpenAiCompatible, AiProviderSelection.Resolve(null, value));

    [Fact]
    public void AnUnknownValueIsAnErrorFromEitherSource()
    {
        var fromOption = Assert.Throws<WipException>(() => AiProviderSelection.Resolve("gpt", null));
        Assert.Contains("--ai-provider", fromOption.Message);
        Assert.Contains("openai-compatible, claude, codex", fromOption.Message);

        var fromEnvironment = Assert.Throws<WipException>(() => AiProviderSelection.Resolve(null, "Claude"));
        Assert.Contains(AiProviderSelection.EnvironmentVariable, fromEnvironment.Message);
    }

    [Fact]
    public void AnUnknownValueIsEchoedWithoutControlCharacters()
    {
        var exception = Assert.Throws<WipException>(() => AiProviderSelection.Resolve(null, "x\nERROR forged"));
        Assert.DoesNotContain("\n", exception.Message);
    }

    // ---- fixed argv and the Q1-A gate defaults ----

    [Fact]
    public void ArgvIsFixed()
    {
        Assert.Equal(ExpectedClaudeArgv, new ClaudeCodeProvider().Arguments);
        Assert.Equal(ExpectedCodexArgv, new CodexProvider().Arguments);
    }

    /// <summary>No version of either CLI has been confirmed to run with every tool off, so both
    /// providers ship closed. Adding a version is a reviewed source change.</summary>
    [Fact]
    public void NoVersionIsConfirmedByDefault()
    {
        Assert.Empty(new ClaudeCodeProvider().ConfirmedVersions);
        Assert.Empty(new CodexProvider().ConfirmedVersions);
    }

    [Fact]
    public void ManagedConfigurationLocationsAreChecked()
    {
        Assert.NotEmpty(new ClaudeCodeProvider().ManagedConfigurationPaths);
        Assert.NotEmpty(new CodexProvider().ManagedConfigurationPaths);
    }

    // ---- environment ----

    [Fact]
    public void ChildEnvironmentKeepsOnlyTheAllowListedNames()
    {
        var source = new Dictionary<string, string>
        {
            ["HOME"] = "/home/user",
            ["PATH"] = "/usr/bin",
            ["CLAUDE_CONFIG_DIR"] = "/home/user/.claude",
            ["CODEX_HOME"] = "/home/user/.codex",
            ["ANTHROPIC_API_KEY"] = "sk-ant-dummy",
            ["ANTHROPIC_BASE_URL"] = "https://elsewhere.example",
            ["ANTHROPIC_MODEL"] = "other",
            ["OPENAI_API_KEY"] = "sk-dummy",
            ["OPENAI_BASE_URL"] = "https://elsewhere.example",
            ["WIP_AI_BASE_URL"] = "http://localhost:1",
            ["WIP_AI_MODEL"] = "m",
            ["DATABASE_URL"] = "postgres://secret",
        };
        Func<string, string?> lookup = name => source.GetValueOrDefault(name);

        var claude = new ClaudeCodeProvider(environment: lookup).BuildEnvironment();
        Assert.Equal(new[] { "CLAUDE_CONFIG_DIR", "HOME", "PATH" }, claude.Keys.Order(StringComparer.Ordinal));

        var codex = new CodexProvider(environment: lookup).BuildEnvironment();
        Assert.Equal(new[] { "CODEX_HOME", "HOME", "PATH" }, codex.Keys.Order(StringComparer.Ordinal));
    }

    // ---- output: Claude ----

    [Fact]
    public void ClaudeSuccessReturnsTheResult() =>
        Assert.Equal("the answer", new ClaudeCodeProvider().ParseOutput(ClaudeSuccess));

    [Theory]
    [InlineData("""{"type":"result","subtype":"error_during_execution","is_error":true,"result":"x"}""", "reported an error")]
    [InlineData("""{"type":"result","subtype":"success","is_error":true,"result":"Invalid API key"}""", "reported an error")]
    [InlineData("""{"type":"result","subtype":"success","is_error":false,"result":"x","permission_denials":[{"tool_name":"Bash"}]}""", "tried to use a tool")]
    [InlineData("""{"type":"result","subtype":"success","is_error":false,"result":"x","num_turns":2}""", "more than one turn")]
    [InlineData("""{"type":"result","subtype":"success","is_error":false,"result":"  "}""", "empty answer")]
    [InlineData("""{"type":"result","subtype":"success","is_error":false}""", "empty answer")]
    [InlineData("""{"type":"assistant"}""", "not a result")]
    [InlineData("""["result"]""", "not a result")]
    [InlineData("""{"type":"result" """, "could not parse")]
    [InlineData("", "could not parse")]
    public void ClaudeRejectsAnythingButACleanSuccess(string stdout, string expected)
    {
        var exception = Assert.Throws<WipException>(() => new ClaudeCodeProvider().ParseOutput(stdout));
        Assert.Contains(expected, exception.Message);
    }

    // ---- output: Codex ----

    [Fact]
    public void CodexSuccessReturnsTheLastMessageOfTheTurnAlone() =>
        Assert.Equal("the answer", new CodexProvider().ParseOutput(CodexSuccess));

    [Theory]
    [InlineData("command_execution")]
    [InlineData("file_change")]
    [InlineData("mcp_tool_call")]
    [InlineData("web_search")]
    [InlineData("todo_list")]
    public void CodexRejectsAnyToolItem(string itemType)
    {
        var stdout = CodexSuccess.Replace(
            "{\"type\":\"turn.completed\"",
            $"{{\"type\":\"item.started\",\"item\":{{\"id\":\"9\",\"type\":\"{itemType}\"}}}}\n{{\"type\":\"turn.completed\"");
        var exception = Assert.Throws<WipException>(() => new CodexProvider().ParseOutput(stdout));
        Assert.Contains("tried to use a tool", exception.Message);
    }

    [Theory]
    [InlineData("""{"type":"turn.failed","error":{"message":"x"}}""", "reported an error")]
    [InlineData("""{"type":"error","message":"x"}""", "reported an error")]
    [InlineData("""{"type":"something.new"}""", "does not accept")]
    [InlineData("""{"type":"turn.started"}""", "does not accept")]
    [InlineData("not json", "could not parse")]
    public void CodexRejectsFailuresAndUnknownEvents(string extraLine, string expected)
    {
        var stdout = CodexSuccess.Replace("{\"type\":\"turn.completed\"", extraLine + "\n{\"type\":\"turn.completed\"");
        var exception = Assert.Throws<WipException>(() => new CodexProvider().ParseOutput(stdout));
        Assert.Contains(expected, exception.Message);
    }

    [Fact]
    public void CodexRejectsAMissingTerminalEvent()
    {
        var stdout = string.Join('\n', CodexSuccess.Split('\n').Where(line => !line.Contains("turn.completed")));
        Assert.Contains("did not complete", Assert.Throws<WipException>(() => new CodexProvider().ParseOutput(stdout)).Message);
    }

    [Fact]
    public void CodexRejectsEventsAfterTheTurn()
    {
        var stdout = CodexSuccess + "\n{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"late\"}}";
        Assert.Contains("after its turn", Assert.Throws<WipException>(() => new CodexProvider().ParseOutput(stdout)).Message);
    }

    [Fact]
    public void CodexRejectsATurnWithoutAMessage()
    {
        const string stdout = """
            {"type":"thread.started"}
            {"type":"turn.started"}
            {"type":"turn.completed"}
            """;
        Assert.Contains("empty answer", Assert.Throws<WipException>(() => new CodexProvider().ParseOutput(stdout)).Message);
    }

    // ---- the gate and the process, with a fake CLI ----

    [Fact]
    public void PassesTheFixedArgvStdinWorkingDirectoryAndEnvironmentToTheChild()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess);
        var prompt = "-leading hyphen\n\"quoted\" 'single' $HOME `tick`\n日本語 \\ end\n";

        var answer = fake.Claude().Generate(prompt, TestContext.Current.CancellationToken);

        Assert.Equal("the answer", answer);
        Assert.Equal(ExpectedClaudeArgv, fake.RecordedArgv());
        Assert.Equal(Encoding.UTF8.GetBytes(prompt), File.ReadAllBytes(fake.Record("stdin")));

        var workingDirectory = File.ReadAllText(fake.Record("pwd")).Trim();
        Assert.NotEqual(Directory.GetCurrentDirectory(), workingDirectory);
        Assert.Equal("0", File.ReadAllText(fake.Record("entries")).Trim());
        Assert.False(Directory.Exists(workingDirectory), "the working directory is removed afterwards");

        var environment = File.ReadAllLines(fake.Record("env"))
            .Select(line => line.Split('=', 2)[0])
            .Where(name => name is not ("PWD" or "SHLVL" or "_" or "OLDPWD"))
            .Order(StringComparer.Ordinal);
        Assert.Equal(new[] { "CLAUDE_CONFIG_DIR", "HOME", "PATH" }, environment);
    }

    [Fact]
    public void CodexReceivesItsArgvIncludingTheTrailingDash()
    {
        SkipOnWindows();
        using var fake = new FakeCli("codex", CodexSuccess);

        Assert.Equal("the answer", fake.Codex().Generate("hello", TestContext.Current.CancellationToken));
        Assert.Equal(ExpectedCodexArgv, fake.RecordedArgv());
    }

    [Fact]
    public void AnUnconfirmedVersionIsRefusedBeforeAnythingIsSent()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess);
        var provider = new ClaudeCodeProvider(
            confirmedVersions: new HashSet<string> { "1.0.0" }, environment: fake.Environment,
            resolveExecutable: fake.Resolve, configurationExists: _ => false);

        var exception = Assert.Throws<WipException>(() => provider.Generate("secret prompt", TestContext.Current.CancellationToken));

        Assert.Contains(FakeVersion, exception.Message);
        Assert.Contains("confirmed: 1.0.0", exception.Message);
        Assert.True(File.Exists(fake.Record("version-ran")));
        Assert.False(File.Exists(fake.Record("stdin")), "the prompt must not reach an unconfirmed CLI");
    }

    [Fact]
    public void TheShippedProvidersRefuseEveryVersion()
    {
        SkipOnWindows();
        using var fake = new FakeCli("codex", CodexSuccess);
        var provider = new CodexProvider(
            environment: fake.Environment, resolveExecutable: fake.Resolve, configurationExists: _ => false);

        var exception = Assert.Throws<WipException>(() => provider.Prepare(TestContext.Current.CancellationToken));

        Assert.Contains("confirmed: none yet", exception.Message);
        Assert.False(File.Exists(fake.Record("stdin")));
    }

    [Fact]
    public void ManagedConfigurationIsRefusedWithoutStartingTheCli()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess);
        var provider = new ClaudeCodeProvider(
            confirmedVersions: new HashSet<string> { FakeVersion }, environment: fake.Environment,
            resolveExecutable: fake.Resolve, configurationExists: _ => true);

        var exception = Assert.Throws<WipException>(() => provider.Prepare(TestContext.Current.CancellationToken));

        Assert.Contains("administrator-managed", exception.Message);
        Assert.False(File.Exists(fake.Record("version-ran")));
    }

    [Fact]
    public void AnUnreadableVersionIsRefused()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess, versionLine: "no digits here");

        var exception = Assert.Throws<WipException>(() => fake.Claude().Prepare(TestContext.Current.CancellationToken));

        Assert.Contains("did not report its version", exception.Message);
    }

    [Fact]
    public void AMissingExecutableNamesTheInstallAndSignInSteps()
    {
        var provider = new ClaudeCodeProvider(resolveExecutable: _ => null, configurationExists: _ => false);

        var exception = Assert.Throws<CommandNotFoundException>(() => provider.Prepare(TestContext.Current.CancellationToken));

        Assert.Contains("claude auth login", exception.Message);
        Assert.Contains("PATH", exception.Message);
    }

    [Fact]
    public void ANonExecutableFileIsRefused()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess);
        if (!OperatingSystem.IsWindows())
        {
            File.SetUnixFileMode(fake.Executable, UnixFileMode.UserRead | UnixFileMode.UserWrite);
        }

        var exception = Assert.Throws<WipException>(() => fake.Claude().Prepare(TestContext.Current.CancellationToken));

        Assert.Contains("not executable", exception.Message);
    }

    [Fact]
    public void ANonZeroExitFailsWithoutEchoingTheCliOutput()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess, exitCode: 1,
            extraBody: "printf 'token sk-DUMMYSECRET\\n' >&2");

        var exception = Assert.Throws<WipException>(() => fake.Claude().Generate("q", TestContext.Current.CancellationToken));

        Assert.Contains("exited with code 1", exception.Message);
        Assert.Contains("claude auth login", exception.Message);
        Assert.DoesNotContain("DUMMYSECRET", exception.Message);
        Assert.DoesNotContain("the answer", exception.Message);
    }

    [Fact]
    public void AnUnsupportedOptionIsReportedAsAnUnsupportedVersion()
    {
        SkipOnWindows();
        using var fake = new FakeCli("codex", "", exitCode: 2,
            extraBody: "printf \"error: unexpected argument '--ignore-rules' found\\n\" >&2");

        var exception = Assert.Throws<WipException>(() => fake.Codex().Generate("q", TestContext.Current.CancellationToken));

        Assert.Contains("rejected an option", exception.Message);
    }

    [Fact]
    public void APromptOverTheLimitIsNotSent()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess);

        var exception = Assert.Throws<WipException>(() =>
            fake.Claude().Generate(new string('x', CliAiProvider.PromptMaxBytes + 1), TestContext.Current.CancellationToken));

        Assert.Contains("nothing was sent", exception.Message);
        Assert.False(File.Exists(fake.Record("stdin")));
    }

    [Fact]
    public void ATimeoutStopsTheCli()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess, extraBody: "sleep 30");
        var provider = new ClaudeCodeProvider(
            new HashSet<string> { FakeVersion }, fake.Environment, fake.Resolve, _ => false)
        {
            RequestTimeout = TimeSpan.FromMilliseconds(500),
        };

        var started = DateTime.UtcNow;
        var exception = Assert.Throws<CliTimeoutException>(() => provider.Generate("q", TestContext.Current.CancellationToken));

        Assert.Contains("did not finish", exception.Message);
        Assert.True(DateTime.UtcNow - started < TimeSpan.FromSeconds(20));
    }

    [Fact]
    public void CancellationStopsTheCliAndPropagates()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess, extraBody: "sleep 30");
        var provider = fake.Claude();
        provider.Prepare(TestContext.Current.CancellationToken);
        using var cancellation = new CancellationTokenSource(TimeSpan.FromMilliseconds(500));

        Assert.ThrowsAny<OperationCanceledException>(() => provider.Generate("q", cancellation.Token));
    }

    [Fact]
    public void OutputOverTheLimitIsRefused()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", "");
        var request = fake.Request(["-c", "head -c 100000 /dev/zero"], stdoutMaxBytes: 1000);

        Assert.Throws<CliOutputTooLargeException>(() =>
            CliProcessRunner.Run(request, TestContext.Current.CancellationToken));
    }

    [Fact]
    public void ALineOverTheLimitIsRefused()
    {
        SkipOnWindows();
        using var fake = new FakeCli("codex", "");
        var request = fake.Request(["-c", "printf 'aaaaaaaaaaaaaaaaaaaa\\n'"], stdoutMaxBytes: 1000) with
        {
            StdoutMaxLineBytes = 10,
        };

        var exception = Assert.Throws<CliOutputTooLargeException>(() =>
            CliProcessRunner.Run(request, TestContext.Current.CancellationToken));
        Assert.Contains("line", exception.Message);
    }

    [Fact]
    public void StdoutAndALargeStderrAreReadTogether()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", "");
        var request = fake.Request(["-c", "head -c 1000000 /dev/zero | tr '\\0' e >&2; printf ok"], stdoutMaxBytes: 1000);

        var result = CliProcessRunner.Run(request, TestContext.Current.CancellationToken);

        Assert.Equal(0, result.ExitCode);
        Assert.Equal("ok", result.Stdout);
        Assert.Equal(CliProcessRunner.StderrKeepBytes, result.StderrHead.Length);
    }

    [Fact]
    public void AChildThatLeavesItsOutputOpenIsNotWaitedOnForever()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", "");
        var request = fake.Request(["-c", "(sleep 10 &) ; printf partial"], stdoutMaxBytes: 1000) with
        {
            PipeDrainGrace = TimeSpan.FromMilliseconds(300),
        };

        var started = DateTime.UtcNow;
        var exception = Assert.Throws<WipException>(() => CliProcessRunner.Run(request, TestContext.Current.CancellationToken));

        Assert.Contains("left its output open", exception.Message);
        Assert.True(DateTime.UtcNow - started < TimeSpan.FromSeconds(8));
    }

    [Fact]
    public void AWorkingDirectoryInsideARepositoryIsRefused()
    {
        using var root = new TemporaryDirectory();
        Directory.CreateDirectory(Path.Combine(root.Path, ".git"));
        var inner = Directory.CreateDirectory(Path.Combine(root.Path, "tmp", "wip-ai-x"));

        var exception = Assert.Throws<WipException>(() => CliAiProvider.RequireCleanAncestors(inner));

        Assert.Contains(".git", exception.Message);
    }

    internal static void SkipOnWindows() =>
        Assert.SkipWhen(OperatingSystem.IsWindows(), "the fake CLI is a /bin/sh script");

    internal sealed class TemporaryDirectory : IDisposable
    {
        internal TemporaryDirectory() => Path = Directory.CreateTempSubdirectory("wip-cli-ai-test-").FullName;
        internal string Path { get; }
        public void Dispose() => Directory.Delete(Path, recursive: true);
    }

    /// <summary>
    /// A fake CLI: answers <c>--version</c> with <paramref name="versionLine"/>; otherwise records
    /// its argv, stdin, working directory and environment under <see cref="RecordDirectory"/>,
    /// runs <paramref name="extraBody"/>, prints the canned output and exits with
    /// <paramref name="exitCode"/>.
    /// </summary>
    internal sealed class FakeCli : IDisposable
    {
        private readonly TemporaryDirectory root = new();
        private readonly Dictionary<string, string> environment;

        internal FakeCli(string name, string output, int exitCode = 0, string extraBody = "",
            string versionLine = FakeVersion + " (fake)")
        {
            RecordDirectory = Directory.CreateDirectory(System.IO.Path.Combine(root.Path, "record")).FullName;
            var bin = Directory.CreateDirectory(System.IO.Path.Combine(root.Path, "bin")).FullName;
            var outputFile = System.IO.Path.Combine(root.Path, "output");
            File.WriteAllText(outputFile, output);
            Executable = System.IO.Path.Combine(bin, name);
            var record = RecordDirectory;
            File.WriteAllText(Executable, $$"""
                #!/bin/sh
                rec='{{record}}'
                if [ "$1" = "--version" ]; then
                  : > "$rec/version-ran"
                  printf '%s\n' '{{versionLine}}'
                  exit 0
                fi
                for a in "$@"; do printf '%s\0' "$a"; done > "$rec/argv"
                pwd > "$rec/pwd"
                ls -A | wc -l > "$rec/entries"
                env > "$rec/env"
                cat > "$rec/stdin"
                {{extraBody}}
                cat '{{outputFile}}'
                exit {{exitCode}}
                """.ReplaceLineEndings("\n"));
            if (!OperatingSystem.IsWindows())
            {
                File.SetUnixFileMode(Executable, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            }

            environment = new Dictionary<string, string>
            {
                ["PATH"] = System.Environment.GetEnvironmentVariable("PATH") ?? "/usr/bin:/bin",
                ["HOME"] = root.Path,
                ["CLAUDE_CONFIG_DIR"] = System.IO.Path.Combine(root.Path, "claude-config"),
                ["ANTHROPIC_API_KEY"] = "sk-ant-DUMMY",
                ["ANTHROPIC_BASE_URL"] = "https://elsewhere.example",
                ["OPENAI_API_KEY"] = "sk-DUMMY",
                ["WIP_AI_BASE_URL"] = "http://localhost:1",
            };
        }

        internal string Executable { get; }
        internal string RecordDirectory { get; }

        internal string? Environment(string name) => environment.GetValueOrDefault(name);

        internal string? Resolve(string name) =>
            name == System.IO.Path.GetFileName(Executable) ? Executable : null;

        internal string Record(string name) => System.IO.Path.Combine(RecordDirectory, name);

        internal string[] RecordedArgv()
        {
            var raw = File.ReadAllText(Record("argv"));
            return raw.Length == 0 ? [] : raw[..^1].Split('\0');
        }

        internal ClaudeCodeProvider Claude() =>
            new(new HashSet<string> { FakeVersion }, Environment, Resolve, _ => false);

        internal CodexProvider Codex() =>
            new(new HashSet<string> { FakeVersion }, Environment, Resolve, _ => false);

        internal CliProcessRequest Request(string[] shellArguments, long stdoutMaxBytes) => new(
            "/bin/sh", shellArguments, null,
            new Dictionary<string, string> { ["PATH"] = environment["PATH"] },
            root.Path, TimeSpan.FromSeconds(20), stdoutMaxBytes);

        public void Dispose() => root.Dispose();
    }
}
