using System.Text;
using System.Text.RegularExpressions;
using Wip.Execution;

namespace Wip.Ai;

/// <summary>
/// An <see cref="IWipAiProvider"/> that runs a vendor's own CLI, which signs in with the user's
/// existing login. wip never reads, copies, stores or logs that login.
/// </summary>
/// <remarks>
/// <para>
/// <b>Safety gate.</b> wip runs a CLI only when it has confirmed that the exact version, with
/// <see cref="Arguments"/>, gives the model no tools at all: no shell, no file access, no web,
/// no MCP servers, no hooks or plugins. <see cref="Prepare"/> enforces that before any prompt
/// is sent:
/// </para>
/// <list type="number">
///   <item>The executable is a native one found by an absolute PATH search.</item>
///   <item>No administrator-managed configuration is present (<see cref="ManagedConfigurationPaths"/>):
///   managed settings can add hooks or tools that no command-line flag turns off.</item>
///   <item><c>--version</c> reports a version in <see cref="ConfirmedVersions"/>. A version
///   nobody has confirmed is refused, newer ones included, since a release can add a tool or
///   change what a flag covers.</item>
/// </list>
/// <para>
/// A version is added to <see cref="ConfirmedVersions"/> in source, together with the record of
/// how it was confirmed; there is no option or environment variable that widens the list.
/// </para>
/// </remarks>
public abstract partial class CliAiProvider : IWipAiProvider
{
    internal const long StdoutMaxBytes = 4 * 1024 * 1024;
    internal const int AnswerMaxCharacters = 1024 * 1024;
    internal const int PromptMaxBytes = 2 * 1024 * 1024;
    internal const long VersionOutputMaxBytes = 64 * 1024;
    private static readonly TimeSpan GenerateTimeout = TimeSpan.FromMinutes(5);
    private static readonly TimeSpan VersionTimeout = TimeSpan.FromSeconds(15);

    /// <summary>
    /// The environment a CLI gets, by name: where the user's home and per-user configuration
    /// live, so the CLI finds its own login, and what the OS needs to start a process. Nothing
    /// else crosses — no API keys, no variables that change the endpoint or model, nothing from
    /// a project's .env.
    /// </summary>
    private static readonly string[] CommonEnvironment =
    [
        "HOME", "USER", "LOGNAME", "PATH", "LANG", "LC_ALL", "LC_CTYPE", "TMPDIR",
        "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "XDG_RUNTIME_DIR",
        "DBUS_SESSION_BUS_ADDRESS",
        "USERPROFILE", "USERNAME", "USERDOMAIN", "HOMEDRIVE", "HOMEPATH", "APPDATA", "LOCALAPPDATA",
        "PROGRAMDATA", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "TEMP", "TMP", "PATHEXT",
    ];

    /// <summary>Files whose presence in an ancestor of the working directory would hand the CLI
    /// a repository or instructions wip did not choose.</summary>
    private static readonly string[] ContextMarkers = [".git", "CLAUDE.md", "CLAUDE.local.md", "AGENTS.md"];

    private readonly Func<string, string?> environment;
    private readonly Func<string, string?>? resolveExecutable;
    private string? executablePath;
    private string? preparedVersion;

    protected CliAiProvider(
        IReadOnlySet<string>? confirmedVersions,
        Func<string, string?>? environment,
        Func<string, string?>? resolveExecutable,
        Func<string, bool>? configurationExists)
    {
        ConfirmedVersions = confirmedVersions ?? DefaultConfirmedVersions;
        this.environment = environment ?? Environment.GetEnvironmentVariable;
        this.resolveExecutable = resolveExecutable;
        ConfigurationExists = configurationExists ?? (path => File.Exists(path) || Directory.Exists(path));
    }

    public abstract AiProviderKind Kind { get; }

    /// <summary>The product name shown to the user, e.g. "Claude Code".</summary>
    public abstract string DisplayName { get; }

    /// <summary>Who receives the prompt, shown before anything is sent.</summary>
    public abstract string ServiceName { get; }

    /// <summary>The command a user runs to sign in, shown when a run fails.</summary>
    public abstract string LoginCommand { get; }

    /// <summary>The fixed argv after the executable. Nothing from the user or the project is
    /// added: the prompt travels on stdin.</summary>
    public abstract IReadOnlyList<string> Arguments { get; }

    /// <summary>The versions confirmed to run with every tool off; empty until one is.</summary>
    public IReadOnlySet<string> ConfirmedVersions { get; }

    /// <summary>The executable's bare name, searched for on PATH.</summary>
    protected abstract string ExecutableName { get; }

    protected abstract IReadOnlySet<string> DefaultConfirmedVersions { get; }

    /// <summary>Variables this CLI needs beyond <see cref="CommonEnvironment"/> to find its login.</summary>
    protected abstract IReadOnlyList<string> ProviderEnvironment { get; }

    /// <summary>Where administrator-managed configuration lives on this OS. Any of them existing
    /// makes <see cref="Prepare"/> refuse.</summary>
    protected internal abstract IReadOnlyList<string> ManagedConfigurationPaths { get; }

    private Func<string, bool> ConfigurationExists { get; }

    /// <summary>Overridden only by tests, which cannot wait out the real deadline.</summary>
    internal TimeSpan RequestTimeout { get; init; } = GenerateTimeout;

    /// <summary>Turns the CLI's stdout into the answer, or throws if it is not a clean,
    /// tool-free success.</summary>
    internal abstract string ParseOutput(string stdout);

    public static CliAiProvider Create(AiProviderKind kind) => kind switch
    {
        AiProviderKind.Claude => new ClaudeCodeProvider(),
        AiProviderKind.Codex => new CodexProvider(),
        _ => throw new ArgumentOutOfRangeException(nameof(kind), kind, "not a CLI provider"),
    };

    /// <summary>The name searched for on PATH. Windows takes the native <c>.exe</c> only: a
    /// <c>.cmd</c> or <c>.bat</c> shim needs a shell to start, which wip does not use.</summary>
    internal string SearchName => OperatingSystem.IsWindows() ? ExecutableName + ".exe" : ExecutableName;

    /// <summary>
    /// Finds the executable, or throws with an install hint. Used by <c>wip doctor</c> as well,
    /// which reports presence only.
    /// </summary>
    public string ResolveExecutable()
    {
        if (executablePath is not null)
        {
            return executablePath;
        }

        var resolver = new CommandResolver(
            [SearchName], $"{DisplayName} CLI ({SearchName})", InstallHint, resolveExecutable);
        var path = resolver.Resolve();
        if (!OperatingSystem.IsWindows() &&
            (File.GetUnixFileMode(path) & (UnixFileMode.UserExecute | UnixFileMode.GroupExecute | UnixFileMode.OtherExecute)) == 0)
        {
            throw new WipException(
                $"{DisplayName} CLI was found at '{path}' but is not executable. Reinstall it, or fix its permissions.");
        }

        return executablePath = path;
    }

    private string InstallHint =>
        $"Install the native {DisplayName} CLI so that `{SearchName}` is on PATH, sign in with " +
        $"`{LoginCommand}`, then run `wip doctor --ai-provider {AiProviderSelection.NameOf(Kind)}`.";

    /// <summary>
    /// Runs every check that does not send data: the executable, managed configuration, and the
    /// confirmed-version gate. Returns the version. Throws <see cref="WipException"/> when the
    /// provider must not run.
    /// </summary>
    public string Prepare(CancellationToken cancellationToken = default)
    {
        var path = ResolveExecutable();
        foreach (var managed in ManagedConfigurationPaths)
        {
            if (ConfigurationExists(managed))
            {
                throw new WipException(
                    $"{DisplayName} has administrator-managed configuration at '{managed}', which can add " +
                    $"hooks or tools that wip cannot turn off. wip does not run the " +
                    $"{AiProviderSelection.NameOf(Kind)} provider while it is present.");
            }
        }

        var version = ReadVersion(path, cancellationToken);
        if (!ConfirmedVersions.Contains(version))
        {
            var confirmed = ConfirmedVersions.Count == 0
                ? "none yet"
                : string.Join(", ", ConfirmedVersions.Order(StringComparer.Ordinal));
            throw new WipException(
                $"wip runs {DisplayName} only in versions confirmed to work with every model tool turned off, " +
                $"and {version} is not one of them (confirmed: {confirmed}). The " +
                $"{AiProviderSelection.NameOf(Kind)} provider is unavailable; use the default " +
                $"openai-compatible provider instead.");
        }

        return preparedVersion = version;
    }

    public string Generate(string prompt, CancellationToken cancellationToken = default)
    {
        // A direct Generate call cannot skip the gate: it runs Prepare unless that already passed.
        if (preparedVersion is null)
        {
            Prepare(cancellationToken);
        }

        var path = executablePath!;

        if (Encoding.UTF8.GetByteCount(prompt) > PromptMaxBytes)
        {
            throw new WipException(
                $"The request for {DisplayName} is larger than the {PromptMaxBytes}-byte limit; nothing was sent");
        }

        var result = RunInCleanDirectory(path, Arguments, prompt, RequestTimeout, StdoutMaxBytes,
            StdoutMaxLineBytes, cancellationToken);
        if (result.ExitCode != 0)
        {
            throw new WipException(FailureMessage(result));
        }

        var answer = ParseOutput(result.Stdout);
        if (answer.Length > AnswerMaxCharacters)
        {
            throw new WipException(
                $"{DisplayName} returned an answer larger than the {AnswerMaxCharacters}-character limit");
        }

        return answer;
    }

    /// <summary>A per-line limit for JSONL output, or null when the output is one document.</summary>
    protected virtual long? StdoutMaxLineBytes => null;

    /// <summary>The environment the child gets: the allow-listed names that are set, nothing else.</summary>
    internal IReadOnlyDictionary<string, string> BuildEnvironment()
    {
        var result = new Dictionary<string, string>(
            OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal);
        foreach (var name in CommonEnvironment.Concat(ProviderEnvironment))
        {
            if (environment(name) is { } value)
            {
                result[name] = value;
            }
        }

        return result;
    }

    private string ReadVersion(string path, CancellationToken cancellationToken)
    {
        CliProcessResult result;
        try
        {
            result = RunInCleanDirectory(path, ["--version"], null, VersionTimeout, VersionOutputMaxBytes, null,
                cancellationToken);
        }
        catch (CliStartException)
        {
            throw;
        }
        catch (WipException exception) when (exception is CliTimeoutException or CliOutputTooLargeException)
        {
            throw new WipException($"{DisplayName} CLI did not report its version: {exception.Message}", exception);
        }

        var match = VersionPattern().Match(result.Stdout);
        if (result.ExitCode != 0 || !match.Success)
        {
            throw new WipException(
                $"{DisplayName} CLI did not report its version (`{SearchName} --version`), so wip cannot " +
                "check that it is a confirmed version");
        }

        return match.Value;
    }

    /// <summary>
    /// Runs the CLI in a new, empty directory under the temp folder, removed afterwards, so it
    /// sees no project files and no repository or instruction files on the way up either.
    /// </summary>
    private CliProcessResult RunInCleanDirectory(
        string path, IReadOnlyList<string> arguments, string? input, TimeSpan timeout, long stdoutMaxBytes,
        long? stdoutMaxLineBytes, CancellationToken cancellationToken)
    {
        var directory = Directory.CreateTempSubdirectory("wip-ai-");
        try
        {
            RequireCleanAncestors(directory);
            return CliProcessRunner.Run(
                new CliProcessRequest(path, arguments, input, BuildEnvironment(), directory.FullName, timeout,
                    stdoutMaxBytes, stdoutMaxLineBytes),
                cancellationToken);
        }
        finally
        {
            try
            {
                directory.Delete(recursive: true);
            }
            catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
            {
                // A leftover empty temp directory is harmless; the result is what matters.
            }
        }
    }

    internal static void RequireCleanAncestors(DirectoryInfo directory)
    {
        for (var current = directory.Parent; current is not null; current = current.Parent)
        {
            foreach (var marker in ContextMarkers)
            {
                var candidate = Path.Combine(current.FullName, marker);
                if (File.Exists(candidate) || Directory.Exists(candidate))
                {
                    throw new WipException(
                        $"The temp folder '{directory.Parent!.FullName}' is inside a directory with '{marker}', " +
                        "which an AI CLI would read as context. Point TMPDIR (TEMP on Windows) at a folder " +
                        "outside any repository.");
                }
            }
        }
    }

    private string FailureMessage(CliProcessResult result)
    {
        if (UnsupportedOption().IsMatch(result.StderrHead))
        {
            return $"{DisplayName} CLI rejected an option wip passes; this version is not supported by wip";
        }

        return $"{DisplayName} exited with code {result.ExitCode} without an answer. Check that " +
               $"`{SearchName}` works on its own; if you are not signed in, run `{LoginCommand}`.";
    }

    [GeneratedRegex(@"\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?")]
    private static partial Regex VersionPattern();

    [GeneratedRegex(@"unknown (option|argument)|unexpected argument|unrecognized (option|argument)",
        RegexOptions.IgnoreCase)]
    private static partial Regex UnsupportedOption();
}
