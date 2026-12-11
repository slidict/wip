using System.Text;
using Wip.Ai;
using Wip.Execution;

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

    // ---- fixed argv and the empty confirmed-version defaults ----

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
        Assert.NotEmpty(new ClaudeCodeProvider().ManagedConfigurationSources);
        Assert.NotEmpty(new CodexProvider().ManagedConfigurationSources);
    }

    /// <summary>Claude Code reads managed policy from the registry on Windows, from managed
    /// preferences on macOS, and under WSL from the Windows folder too.</summary>
    [Fact]
    public void ClaudeManagedSourcesCoverEveryPlaceItReadsPolicyFrom()
    {
        var sources = new ClaudeCodeProvider().ManagedConfigurationSources;
        if (OperatingSystem.IsWindows())
        {
            Assert.Contains(@"HKLM\SOFTWARE\Policies\ClaudeCode", sources);
            Assert.Contains(@"HKCU\SOFTWARE\Policies\ClaudeCode", sources);
        }
        else if (OperatingSystem.IsMacOS())
        {
            Assert.Contains("/Library/Managed Preferences/com.anthropic.claudecode.plist", sources);
        }
        else
        {
            Assert.Contains("/etc/claude-code", sources);
            Assert.Contains("/mnt/c/Program Files/ClaudeCode", sources);
        }
    }

    [Fact]
    public void FindManagedConfigurationNamesTheSourceThatExists()
    {
        var sources = new ClaudeCodeProvider().ManagedConfigurationSources;
        var present = sources[^1];
        var provider = new ClaudeCodeProvider(configurationExists: source => source == present);

        Assert.Equal(present, provider.FindManagedConfiguration());
        Assert.Null(new ClaudeCodeProvider(configurationExists: _ => false).FindManagedConfiguration());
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
            ["SSL_CERT_FILE"] = "/etc/ssl/corp.pem",
            ["SSL_CERT_DIR"] = "/etc/ssl/certs",
            ["NODE_EXTRA_CA_CERTS"] = "/etc/ssl/corp.pem",
            ["CODEX_CA_CERTIFICATE"] = "/etc/ssl/corp.pem",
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
        Assert.Equal(
            new[] { "CLAUDE_CONFIG_DIR", "HOME", "NODE_EXTRA_CA_CERTS", "PATH", "SSL_CERT_DIR", "SSL_CERT_FILE" },
            claude.Keys.Order(StringComparer.Ordinal));

        var codex = new CodexProvider(environment: lookup).BuildEnvironment();
        Assert.Equal(
            new[] { "CODEX_CA_CERTIFICATE", "CODEX_HOME", "HOME", "PATH", "SSL_CERT_DIR", "SSL_CERT_FILE" },
            codex.Keys.Order(StringComparer.Ordinal));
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
    [InlineData("""{"type":"result","subtype":"success","is_error":false,"num_turns":1,"permission_denials":[],"result":"  "}""", "empty answer")]
    [InlineData("""{"type":"result","subtype":"success","is_error":false,"num_turns":1,"permission_denials":[]}""", "empty answer")]
    [InlineData("""{"type":"result","subtype":"success","is_error":false,"permission_denials":[],"result":"x"}""", "one-turn, no-denial")]
    [InlineData("""{"type":"result","subtype":"success","is_error":false,"num_turns":2.0,"permission_denials":[],"result":"x"}""", "one-turn, no-denial")]
    [InlineData("""{"type":"result","subtype":"success","is_error":false,"num_turns":"1","permission_denials":[],"result":"x"}""", "one-turn, no-denial")]
    [InlineData("""{"type":"result","subtype":"success","is_error":false,"num_turns":0,"permission_denials":[],"result":"x"}""", "one-turn, no-denial")]
    [InlineData("""{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"x"}""", "one-turn, no-denial")]
    [InlineData("""{"type":"result","subtype":"success","is_error":false,"num_turns":1,"permission_denials":{},"result":"x"}""", "one-turn, no-denial")]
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

    /// <summary>Codex's own error item is an error, not tool use, but still fails the run.</summary>
    [Fact]
    public void CodexReportsAnErrorItemAsAnError()
    {
        var stdout = CodexSuccess.Replace(
            "{\"type\":\"turn.completed\"",
            "{\"type\":\"item.completed\",\"item\":{\"id\":\"9\",\"type\":\"error\",\"message\":\"deprecated\"}}\n{\"type\":\"turn.completed\"");
        var exception = Assert.Throws<WipException>(() => new CodexProvider().ParseOutput(stdout));
        Assert.Contains("reported an error during its turn", exception.Message);
        Assert.DoesNotContain("tool", exception.Message);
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
            resolveExecutable: fake.Resolve, configurationExists: _ => false)
        {
            CleanDirectoryRoot = fake.Root,
        };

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
            environment: fake.Environment, resolveExecutable: fake.Resolve, configurationExists: _ => false)
        {
            CleanDirectoryRoot = fake.Root,
        };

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

    /// <summary>Only one whole line in the provider's own format counts: an update notice that
    /// mentions a confirmed version must not let another version through.</summary>
    [Theory]
    [InlineData("claude", "A new version 9.9.9 is available\n1.0.0 (Claude Code)", "1.0.0 is not one of them")]
    [InlineData("claude", "9.9.9 (Claude Code)\n9.9.9 (Claude Code)", "did not report its version")]
    [InlineData("claude", "9.9.9", "did not report its version")]
    [InlineData("claude", "codex-cli 9.9.9", "did not report its version")]
    [InlineData("codex", "codex-cli 9.9.9 is out\ncodex-cli 1.0.0", "1.0.0 is not one of them")]
    [InlineData("codex", "9.9.9 (Claude Code)", "did not report its version")]
    public void TheVersionIsOneWholeLineInTheProviderFormat(string name, string versionOutput, string expected)
    {
        SkipOnWindows();
        using var fake = new FakeCli(name, ClaudeSuccess, versionLine: versionOutput);
        CliAiProvider provider = name == "claude" ? fake.Claude() : fake.Codex();

        var exception = Assert.Throws<WipException>(() => provider.Prepare(TestContext.Current.CancellationToken));

        Assert.Contains(expected, exception.Message);
    }

    [Theory]
    [InlineData("claude", "  9.9.9 (Claude Code)  \r")]
    [InlineData("codex", "WARNING: something\ncodex-cli 9.9.9")]
    public void AConfirmedVersionLineIsAccepted(string name, string versionOutput)
    {
        SkipOnWindows();
        using var fake = new FakeCli(name, ClaudeSuccess, versionLine: versionOutput);
        CliAiProvider provider = name == "claude" ? fake.Claude() : fake.Codex();

        Assert.Equal(FakeVersion, provider.Prepare(TestContext.Current.CancellationToken));
    }

    /// <summary>The gate runs again right before the prompt goes out, so a CLI updated after an
    /// earlier Prepare is refused, not sent the prompt.</summary>
    [Fact]
    public void GenerateChecksTheVersionAgainRightBeforeTheRun()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess);
        var provider = fake.Claude();
        provider.Prepare(TestContext.Current.CancellationToken);

        fake.SetVersionLine("10.0.0 (Claude Code)");
        var exception = Assert.Throws<WipException>(() => provider.Generate("secret prompt", TestContext.Current.CancellationToken));

        Assert.Contains("10.0.0 is not one of them", exception.Message);
        Assert.False(File.Exists(fake.Record("stdin")), "the prompt must not reach a CLI that changed");
    }

    /// <summary>The file at the end of the PATH entry's links is what the gate checks and what
    /// runs, so an updater that points the link elsewhere later does not change it.</summary>
    [Fact]
    public void TheLinkTargetThatPassedTheGateIsWhatRuns()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess);
        using var links = new TemporaryDirectory();
        var other = Path.Combine(links.Path, "other");
        File.WriteAllText(other, $"#!/bin/sh\n: > '{fake.Record("other-ran")}'\necho '9.9.9 (Claude Code)'\n");
        if (!OperatingSystem.IsWindows())
        {
            File.SetUnixFileMode(other, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        }

        var link = Path.Combine(links.Path, "claude");
        File.CreateSymbolicLink(link, fake.Executable);
        var provider = new ClaudeCodeProvider(
            new HashSet<string> { FakeVersion }, fake.Environment,
            name => name == "claude" ? link : null, _ => false)
        {
            CleanDirectoryRoot = fake.Root,
        };

        Assert.Equal(fake.Executable, provider.ResolveExecutable());
        provider.Prepare(TestContext.Current.CancellationToken);
        File.Delete(link);
        File.CreateSymbolicLink(link, other);

        Assert.Equal("the answer", provider.Generate("q", TestContext.Current.CancellationToken));
        Assert.False(File.Exists(fake.Record("other-ran")));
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

    /// <summary>A file the search refuses does not end it: the next PATH entry is tried.</summary>
    [Fact]
    public void ThePathSearchGoesOnPastAFileItRefuses()
    {
        using var root = new TemporaryDirectory();
        var first = Directory.CreateDirectory(Path.Combine(root.Path, "first")).FullName;
        var second = Directory.CreateDirectory(Path.Combine(root.Path, "second")).FullName;
        File.WriteAllText(Path.Combine(first, "tool.bin"), "stale");
        File.WriteAllText(Path.Combine(second, "tool.bin"), "working");
        var path = first + Path.PathSeparator + second;

        Assert.Equal(Path.Combine(first, "tool.bin"), CommandResolver.FindExecutable("tool.bin", path, _ => true));
        Assert.Equal(
            Path.Combine(second, "tool.bin"),
            CommandResolver.FindExecutable("tool.bin", path, candidate => !candidate.StartsWith(first, StringComparison.Ordinal)));
        Assert.Null(CommandResolver.FindExecutable("tool.bin", path, _ => false));
    }

    /// <summary>On Unix a non-executable copy early on PATH is skipped, as a shell skips it.</summary>
    [Fact]
    public void ANonExecutableFileEarlyOnPathDoesNotHideALaterOne()
    {
        SkipOnWindows();
        using var root = new TemporaryDirectory();
        var first = Directory.CreateDirectory(Path.Combine(root.Path, "first")).FullName;
        var second = Directory.CreateDirectory(Path.Combine(root.Path, "second")).FullName;
        File.WriteAllText(Path.Combine(first, "claude"), "stale");
        File.WriteAllText(Path.Combine(second, "claude"), "#!/bin/sh\n");
        if (!OperatingSystem.IsWindows())
        {
            File.SetUnixFileMode(Path.Combine(first, "claude"), UnixFileMode.UserRead | UnixFileMode.UserWrite);
            File.SetUnixFileMode(Path.Combine(second, "claude"),
                UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        }

        Assert.Equal(
            Path.Combine(second, "claude"),
            CommandResolver.FindExecutable("claude", first + Path.PathSeparator + second, CliAiProvider.IsRunnable));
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
            CleanDirectoryRoot = fake.Root,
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
        var pidFile = fake.Record("leftover-pid");
        var request = fake.Request(["-c", $"(sleep 10 & echo $! > '{pidFile}') ; printf partial"], stdoutMaxBytes: 1000) with
        {
            PipeDrainGrace = TimeSpan.FromMilliseconds(300),
        };

        var started = DateTime.UtcNow;
        var exception = Assert.Throws<WipException>(() => CliProcessRunner.Run(request, TestContext.Current.CancellationToken));

        Assert.Contains("left its input or output open", exception.Message);
        Assert.True(DateTime.UtcNow - started < TimeSpan.FromSeconds(8));
        AssertStopped(int.Parse(File.ReadAllText(pidFile).Trim(), System.Globalization.CultureInfo.InvariantCulture));
    }

    /// <summary>A descendant that inherited stdin and never reads it cannot block the prompt write
    /// past the drain grace, and it is stopped with the run.</summary>
    [Fact]
    public void AChildThatHoldsStdinWithoutReadingDoesNotBlockTheRun()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", "");
        var pidFile = fake.Record("stdin-holder-pid");
        var request = fake.Request(
            // Through fd 3: dash gives a background job /dev/null even for an explicit <&0.
            ["-c", $"exec 3<&0; sleep 10 <&3 >/dev/null 2>&1 3<&- & echo $! > '{pidFile}'; exit 0"], stdoutMaxBytes: 1000) with
        {
            StandardInput = new string('x', 1024 * 1024),
            PipeDrainGrace = TimeSpan.FromMilliseconds(300),
        };

        var started = DateTime.UtcNow;
        var exception = Assert.Throws<WipException>(() => CliProcessRunner.Run(request, TestContext.Current.CancellationToken));

        Assert.Contains("left its input or output open", exception.Message);
        Assert.True(DateTime.UtcNow - started < TimeSpan.FromSeconds(8));
        AssertStopped(int.Parse(File.ReadAllText(pidFile).Trim(), System.Globalization.CultureInfo.InvariantCulture));
    }

    [Theory]
    [InlineData(".git", true)]
    [InlineData("AGENTS.override.md", false)]
    [InlineData(".claude", true)]
    [InlineData(".codex", true)]
    public void AWorkingDirectoryBelowARepositoryOrInstructionsIsRefused(string marker, bool isDirectory)
    {
        using var root = new TemporaryDirectory();
        var path = Path.Combine(root.Path, marker);
        if (isDirectory)
        {
            Directory.CreateDirectory(path);
        }
        else
        {
            File.WriteAllText(path, "instructions");
        }

        var inner = Directory.CreateDirectory(Path.Combine(root.Path, "tmp", "wip-ai-x"));

        var exception = Assert.Throws<WipException>(
            () => CliAiProvider.RequireCleanAncestors(inner, home: null, top: root.Path));

        Assert.Contains(marker, exception.Message);

        // Windows takes the temp folder from TMP before TEMP, so moving TEMP alone may not help.
        Assert.Contains("on Windows TMP, or TEMP when TMP is not set", exception.Message);
    }

    /// <summary>The CLIs' own per-user folders live in the home directory, which is an ancestor
    /// of the temp folder on Windows; only there are they allowed.</summary>
    [Fact]
    public void TheCliSettingsFoldersAreAllowedInTheHomeDirectoryOnly()
    {
        using var root = new TemporaryDirectory();
        Directory.CreateDirectory(Path.Combine(root.Path, ".claude"));
        Directory.CreateDirectory(Path.Combine(root.Path, ".codex"));
        var inner = Directory.CreateDirectory(Path.Combine(root.Path, "tmp", "wip-ai-x"));

        CliAiProvider.RequireCleanAncestors(inner, home: root.Path + Path.DirectorySeparatorChar, top: root.Path);

        File.WriteAllText(Path.Combine(root.Path, "AGENTS.md"), "instructions");
        Assert.Throws<WipException>(() => CliAiProvider.RequireCleanAncestors(inner, home: root.Path, top: root.Path));
    }

    /// <summary>The usual Windows layout: TEMP is <c>%USERPROFILE%\AppData\Local\Temp</c> and the
    /// profile holds the CLIs' folders. That is allowed; the same folder between the home
    /// directory and the temp folder is not.</summary>
    [Fact]
    public void ATempFolderInsideTheHomeDirectoryIsAllowed()
    {
        using var root = new TemporaryDirectory();
        var home = Path.Combine(root.Path, "home");
        Directory.CreateDirectory(Path.Combine(home, ".claude"));
        Directory.CreateDirectory(Path.Combine(home, ".codex"));
        var inner = Directory.CreateDirectory(Path.Combine(home, "AppData", "Local", "Temp", "wip-ai-x"));

        CliAiProvider.RequireCleanAncestors(inner, home: home, top: root.Path);
        if (OperatingSystem.IsWindows())
        {
            CliAiProvider.RequireCleanAncestors(inner, home: home.ToUpperInvariant(), top: root.Path);
        }

        Directory.CreateDirectory(Path.Combine(home, "AppData", ".claude"));
        var exception = Assert.Throws<WipException>(
            () => CliAiProvider.RequireCleanAncestors(inner, home: home, top: root.Path));
        Assert.Contains(".claude", exception.Message);
    }

    /// <summary>On Windows TEMP can name the profile with an 8.3 short name while USERPROFILE
    /// uses the long one, or the other way round; the home directory is still recognised, since
    /// both sides are compared after full-path normalization expands the short names.</summary>
    [Fact]
    public void AShortNameForTheHomeDirectoryStillMatchesItsLongName()
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "8.3 short names exist on Windows only");
        using var root = new TemporaryDirectory();
        var home = Path.Combine(root.Path, "LongHomeDirectoryName");
        Directory.CreateDirectory(Path.Combine(home, ".claude"));
        Directory.CreateDirectory(Path.Combine(home, "AppData", "wip-ai-x"));
        var shortHome = ShortName(home);
        Assert.SkipWhen(
            shortHome is null || string.Equals(shortHome, home, StringComparison.OrdinalIgnoreCase),
            "this volume has no 8.3 short names");

        CliAiProvider.RequireCleanAncestors(
            new DirectoryInfo(Path.Combine(shortHome!, "AppData", "wip-ai-x")), home: home, top: root.Path);
        CliAiProvider.RequireCleanAncestors(
            new DirectoryInfo(Path.Combine(home, "AppData", "wip-ai-x")), home: shortHome, top: root.Path);

        Directory.CreateDirectory(Path.Combine(home, "AppData", ".claude"));
        Assert.Throws<WipException>(() => CliAiProvider.RequireCleanAncestors(
            new DirectoryInfo(Path.Combine(shortHome!, "AppData", "wip-ai-x")), home: home, top: root.Path));
    }

    /// <summary>The 8.3 short form of an existing path, as cmd's <c>%~s</c> gives it.</summary>
    private static string? ShortName(string path)
    {
        var startInfo = new System.Diagnostics.ProcessStartInfo("cmd.exe")
        {
            Arguments = $"/d /c for %I in (\"{path}\") do @echo %~sI",
            RedirectStandardOutput = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        using var process = System.Diagnostics.Process.Start(startInfo)!;
        var output = process.StandardOutput.ReadToEnd().Trim();
        process.WaitForExit();
        return process.ExitCode == 0 && output.Length > 0 ? output : null;
    }

    /// <summary>The bound a test passes is still checked itself, and nothing above it is.</summary>
    [Fact]
    public void TheAncestorCheckStopsAfterTheGivenTop()
    {
        using var root = new TemporaryDirectory();
        File.WriteAllText(Path.Combine(root.Path, "AGENTS.md"), "instructions");
        var top = Directory.CreateDirectory(Path.Combine(root.Path, "top")).FullName;
        var inner = Directory.CreateDirectory(Path.Combine(top, "wip-ai-x"));

        CliAiProvider.RequireCleanAncestors(inner, home: null, top: top);

        File.WriteAllText(Path.Combine(top, "AGENTS.md"), "instructions");
        Assert.Throws<WipException>(() => CliAiProvider.RequireCleanAncestors(inner, home: null, top: top));
    }

    [Fact]
    public void TheWorkingDirectoryIsMadeInTheGivenRootAndRemovedAfterwards()
    {
        SkipOnWindows();
        using var fake = new FakeCli("claude", ClaudeSuccess);

        fake.Claude().Generate("q", TestContext.Current.CancellationToken);

        var workingDirectory = File.ReadAllText(fake.Record("pwd")).Trim();
        Assert.Equal(Path.GetFullPath(fake.Root), Path.GetDirectoryName(workingDirectory));
        Assert.False(Directory.Exists(workingDirectory));
    }

    /// <summary>A Ctrl-C can stop the CLI before wip's handler cancels the token. An exit code
    /// that means an interruption waits for that cancellation; any other exit code does not.</summary>
    [Theory]
    [InlineData(130)]
    [InlineData(143)]
    [InlineData(unchecked((int)0xC000013A))]
    public void AnInterruptExitWaitsForTheCancellation(int exitCode)
    {
        using var cancellation = new CancellationTokenSource(TimeSpan.FromMilliseconds(100));

        Assert.ThrowsAny<OperationCanceledException>(
            () => CliAiProvider.ThrowIfInterrupted(exitCode, cancellation.Token, TimeSpan.FromSeconds(30)));
    }

    [Fact]
    public void AnOrdinaryFailureDoesNotWaitForACancellation()
    {
        using var cancellation = new CancellationTokenSource(TimeSpan.FromSeconds(30));

        CliAiProvider.ThrowIfInterrupted(1, cancellation.Token, TimeSpan.FromSeconds(30));
        CliAiProvider.ThrowIfInterrupted(0, cancellation.Token, TimeSpan.FromSeconds(30));
        Assert.False(cancellation.IsCancellationRequested);
    }

    [Fact]
    public void AnInterruptExitWithoutACancellationIsAPlainFailure()
    {
        using var cancellation = new CancellationTokenSource();

        CliAiProvider.ThrowIfInterrupted(130, cancellation.Token, TimeSpan.FromMilliseconds(50));
        CliAiProvider.ThrowIfInterrupted(130, CancellationToken.None, TimeSpan.FromSeconds(30));
    }

    /// <summary>Waits briefly for a process to be gone (or a zombie nobody has reaped yet).</summary>
    private static void AssertStopped(int pid)
    {
        var deadline = DateTime.UtcNow + TimeSpan.FromSeconds(3);
        while (DateTime.UtcNow < deadline)
        {
            var stat = $"/proc/{pid}/stat";
            if (!File.Exists(stat))
            {
                return;
            }

            try
            {
                var text = File.ReadAllText(stat);
                if (text[(text.LastIndexOf(')') + 2)..].StartsWith('Z'))
                {
                    return;
                }
            }
            catch (IOException)
            {
                return;
            }

            Thread.Sleep(50);
        }

        Assert.Fail($"process {pid} is still running");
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
            string? versionLine = null)
        {
            RecordDirectory = Directory.CreateDirectory(System.IO.Path.Combine(root.Path, "record")).FullName;
            var bin = Directory.CreateDirectory(System.IO.Path.Combine(root.Path, "bin")).FullName;
            var outputFile = System.IO.Path.Combine(root.Path, "output");
            File.WriteAllText(outputFile, output);
            versionFile = System.IO.Path.Combine(root.Path, "version");
            SetVersionLine(versionLine ?? (name == "codex" ? $"codex-cli {FakeVersion}" : $"{FakeVersion} (Claude Code)"));
            Executable = System.IO.Path.Combine(bin, name);
            var record = RecordDirectory;
            File.WriteAllText(Executable, $$"""
                #!/bin/sh
                rec='{{record}}'
                if [ "$1" = "--version" ]; then
                  : > "$rec/version-ran"
                  cat '{{versionFile}}'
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

        private readonly string versionFile;

        internal string Executable { get; }
        internal string RecordDirectory { get; }

        /// <summary>What <c>--version</c> prints from now on, as an updater would change it.</summary>
        internal void SetVersionLine(string text) => File.WriteAllText(versionFile, text + "\n");

        internal string? Environment(string name) => environment.GetValueOrDefault(name);

        internal string? Resolve(string name) =>
            name == System.IO.Path.GetFileName(Executable) ? Executable : null;

        internal string Record(string name) => System.IO.Path.Combine(RecordDirectory, name);

        internal string[] RecordedArgv()
        {
            var raw = File.ReadAllText(Record("argv"));
            return raw.Length == 0 ? [] : raw[..^1].Split('\0');
        }

        /// <summary>The fake's own folder, where its providers make their working directory so the
        /// ancestor check sees only folders the test made.</summary>
        internal string Root => root.Path;

        internal ClaudeCodeProvider Claude() =>
            new(new HashSet<string> { FakeVersion }, Environment, Resolve, _ => false) { CleanDirectoryRoot = Root };

        internal CodexProvider Codex() =>
            new(new HashSet<string> { FakeVersion }, Environment, Resolve, _ => false) { CleanDirectoryRoot = Root };

        internal CliProcessRequest Request(string[] shellArguments, long stdoutMaxBytes) => new(
            "/bin/sh", shellArguments, null,
            new Dictionary<string, string> { ["PATH"] = environment["PATH"] },
            root.Path, TimeSpan.FromSeconds(20), stdoutMaxBytes);

        public void Dispose() => root.Dispose();
    }
}
