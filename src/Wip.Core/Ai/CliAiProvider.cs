using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32;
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
/// is sent, and <see cref="Generate"/> runs it again right before every run:
/// </para>
/// <list type="number">
///   <item>The executable is found by an absolute PATH search, and its final link target is
///   what runs, so an updater that moves the link later does not change which file runs.</item>
///   <item>No administrator-managed configuration is present (<see cref="ManagedConfigurationSources"/>):
///   managed settings can add hooks or tools that no command-line flag turns off.</item>
///   <item><c>--version</c> prints exactly one version line in the provider's format, and that
///   version is in <see cref="ConfirmedVersions"/>. A version nobody has confirmed is refused,
///   newer ones included, since a release can add a tool or change what a flag covers.</item>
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
    private static readonly TimeSpan InterruptGrace = TimeSpan.FromSeconds(1);

    /// <summary>
    /// The environment a CLI gets, by name: where the user's home and per-user configuration
    /// live, so the CLI finds its own login, what the OS needs to start a process, and the
    /// CA-bundle locations, so a CLI trusts the same certificate authorities it trusts on its
    /// own (a TLS-inspecting network adds one). A CA bundle only adds trusted roots; it cannot
    /// change the endpoint, the model or the tools. Nothing else crosses — no API keys, no
    /// variables that change the endpoint or model, nothing from a project's .env.
    /// </summary>
    private static readonly string[] CommonEnvironment =
    [
        "HOME", "USER", "LOGNAME", "PATH", "LANG", "LC_ALL", "LC_CTYPE", "TMPDIR",
        "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "XDG_RUNTIME_DIR",
        "DBUS_SESSION_BUS_ADDRESS",
        "USERPROFILE", "USERNAME", "USERDOMAIN", "HOMEDRIVE", "HOMEPATH", "APPDATA", "LOCALAPPDATA",
        "PROGRAMDATA", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "TEMP", "TMP", "PATHEXT",
        "SSL_CERT_FILE", "SSL_CERT_DIR",
    ];

    /// <summary>Files and folders whose presence in an ancestor of the working directory would
    /// hand the CLI a repository, instructions or project settings wip did not choose.</summary>
    private static readonly string[] ContextMarkers =
        [".git", "CLAUDE.md", "CLAUDE.local.md", "AGENTS.md", "AGENTS.override.md", ".claude", ".codex"];

    /// <summary>Markers that are also each CLI's per-user configuration folder, so they are
    /// expected in the user's home directory and refused only in other ancestors.</summary>
    private static readonly string[] UserConfigurationMarkers = [".claude", ".codex"];

    private readonly Func<string, string?> environment;
    private readonly Func<string, string?>? resolveExecutable;
    private string? executablePath;

    protected CliAiProvider(
        IReadOnlySet<string>? confirmedVersions,
        Func<string, string?>? environment,
        Func<string, string?>? resolveExecutable,
        Func<string, bool>? configurationExists)
    {
        ConfirmedVersions = confirmedVersions ?? DefaultConfirmedVersions;
        this.environment = environment ?? Environment.GetEnvironmentVariable;
        this.resolveExecutable = resolveExecutable;
        ConfigurationExists = configurationExists ?? ManagedSourceExists;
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

    /// <summary>Variables this CLI needs beyond <see cref="CommonEnvironment"/> to find its login
    /// and its CA bundle.</summary>
    protected abstract IReadOnlyList<string> ProviderEnvironment { get; }

    /// <summary>Where administrator-managed configuration lives on this OS: files and folders,
    /// and on Windows registry keys written as <c>HKLM\...</c> or <c>HKCU\...</c>. Any of them
    /// existing makes <see cref="Prepare"/> refuse. Policies a vendor's server delivers at run
    /// time are not visible here.</summary>
    protected internal abstract IReadOnlyList<string> ManagedConfigurationSources { get; }

    /// <summary>The whole line <c>--version</c> prints, with the version in a group named
    /// <c>version</c>.</summary>
    protected abstract Regex VersionLine { get; }

    private Func<string, bool> ConfigurationExists { get; }

    /// <summary>Overridden only by tests, which cannot wait out the real deadline.</summary>
    internal TimeSpan RequestTimeout { get; init; } = GenerateTimeout;

    /// <summary>For tests only: the folder to make the clean working directory in instead of the
    /// temp folder. The ancestor check then stops at this folder, so a test does not depend on
    /// what lies above it on the machine that runs it. Null in production.</summary>
    internal string? CleanDirectoryRoot { get; init; }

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

        // The default search skips a file that cannot run, as a shell does, so a stale copy
        // early on PATH does not hide a working one later.
        var resolver = new CommandResolver(
            [SearchName], $"{DisplayName} CLI ({SearchName})", InstallHint,
            resolveExecutable ?? (name => CommandResolver.FindExecutable(
                name, Environment.GetEnvironmentVariable("PATH"), IsRunnable)));
        var found = resolver.Resolve();
        string path;
        try
        {
            // The file at the end of the links, not the link: an updater that points the link
            // at another version later does not change which file the gate checked and runs.
            path = File.ResolveLinkTarget(found, returnFinalTarget: true)?.FullName ?? found;
            if (!File.Exists(path))
            {
                throw new WipException(
                    $"{DisplayName} CLI was found at '{found}' but its link does not lead to a file. Reinstall it.");
            }

            if (!OperatingSystem.IsWindows() && !HasExecuteBit(path))
            {
                throw new WipException(
                    $"{DisplayName} CLI was found at '{path}' but is not executable. Reinstall it, or fix its permissions.");
            }
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            throw new WipException(
                $"{DisplayName} CLI was found at '{found}' but wip could not follow it to a file it can run. " +
                "Reinstall it.", exception);
        }

        return executablePath = path;
    }

    /// <summary>Whether the PATH search takes <paramref name="path"/>: on Unix the file its links
    /// lead to must exist and carry an execute bit. Every file counts on Windows.</summary>
    internal static bool IsRunnable(string path)
    {
        if (OperatingSystem.IsWindows())
        {
            return true;
        }

        try
        {
            var target = File.ResolveLinkTarget(path, returnFinalTarget: true)?.FullName ?? path;
            return File.Exists(target) && HasExecuteBit(target);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }

    [System.Runtime.Versioning.UnsupportedOSPlatform("windows")]
    private static bool HasExecuteBit(string path) =>
        (File.GetUnixFileMode(path) & (UnixFileMode.UserExecute | UnixFileMode.GroupExecute | UnixFileMode.OtherExecute)) != 0;

    private string InstallHint =>
        $"Install the {DisplayName} CLI so that `{SearchName}` is on PATH, sign in with " +
        $"`{LoginCommand}`, then run `wip doctor --ai-provider {AiProviderSelection.NameOf(Kind)}`.";

    /// <summary>The first administrator-managed configuration source that exists, or null.
    /// Starts no process, so <c>wip doctor</c> uses it too.</summary>
    public string? FindManagedConfiguration() => ManagedConfigurationSources.FirstOrDefault(ConfigurationExists);

    /// <summary>
    /// Runs every check that does not send data: the executable, managed configuration, and the
    /// confirmed-version gate. Returns the version. Throws <see cref="WipException"/> when the
    /// provider must not run.
    /// </summary>
    public string Prepare(CancellationToken cancellationToken = default)
    {
        var path = ResolveExecutable();
        if (FindManagedConfiguration() is { } managed)
        {
            throw new WipException(
                $"{DisplayName} has administrator-managed configuration at '{managed}', which can add " +
                $"hooks or tools that wip cannot turn off. wip does not run the " +
                $"{AiProviderSelection.NameOf(Kind)} provider while it is present.");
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

        return version;
    }

    public string Generate(string prompt, CancellationToken cancellationToken = default)
    {
        if (Encoding.UTF8.GetByteCount(prompt) > PromptMaxBytes)
        {
            throw new WipException(
                $"The request for {DisplayName} is larger than the {PromptMaxBytes}-byte limit; nothing was sent");
        }

        // The gate runs again right before the prompt goes out, even after an earlier Prepare:
        // minutes can pass while the user types, and the file can be replaced in that time.
        Prepare(cancellationToken);
        var path = executablePath!;

        var result = RunInCleanDirectory(path, Arguments, prompt, RequestTimeout, StdoutMaxBytes,
            StdoutMaxLineBytes, cancellationToken);

        // A Ctrl-C reaches the CLI too, and it can exit before wip sees the cancellation; that
        // is an interruption, not a failed run.
        ThrowIfInterrupted(result.ExitCode, cancellationToken, InterruptGrace);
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

    /// <summary>
    /// Throws if the run was interrupted. A CLI that a Ctrl-C stopped (exit 130 or 143 on Unix,
    /// STATUS_CONTROL_C_EXIT on Windows) can return before wip's own Ctrl-C handler has run on
    /// the thread pool, so for those exit codes wip waits up to <paramref name="grace"/> for the
    /// cancellation instead of reporting a failed run with a sign-in hint.
    /// </summary>
    internal static void ThrowIfInterrupted(int exitCode, CancellationToken cancellationToken, TimeSpan grace)
    {
        if (exitCode is 130 or 143 or unchecked((int)0xC000013A) &&
            cancellationToken.CanBeCanceled && !cancellationToken.IsCancellationRequested)
        {
            cancellationToken.WaitHandle.WaitOne(grace);
        }

        cancellationToken.ThrowIfCancellationRequested();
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

        ThrowIfInterrupted(result.ExitCode, cancellationToken, InterruptGrace);

        // Only a whole line in the provider's own format counts, and only when there is exactly
        // one: an update notice or a warning that mentions another version must not decide.
        var versions = result.Stdout.Split('\n')
            .Select(line => VersionLine.Match(line.Trim()))
            .Where(match => match.Success)
            .Select(match => match.Groups["version"].Value)
            .ToList();
        if (result.ExitCode != 0 || versions.Count != 1)
        {
            throw new WipException(
                $"{DisplayName} CLI did not report its version (`{SearchName} --version`), so wip cannot " +
                "check that it is a confirmed version");
        }

        return versions[0];
    }

    /// <summary>
    /// Runs the CLI in a new, empty directory under the temp folder, removed afterwards, so it
    /// sees no project files and no repository or instruction files on the way up either.
    /// </summary>
    private CliProcessResult RunInCleanDirectory(
        string path, IReadOnlyList<string> arguments, string? input, TimeSpan timeout, long stdoutMaxBytes,
        long? stdoutMaxLineBytes, CancellationToken cancellationToken)
    {
        var directory = CleanDirectoryRoot is null
            ? Directory.CreateTempSubdirectory("wip-ai-")
            : Directory.CreateDirectory(Path.Combine(CleanDirectoryRoot, "wip-ai-" + Path.GetRandomFileName()));
        try
        {
            RequireCleanAncestors(
                directory, environment(OperatingSystem.IsWindows() ? "USERPROFILE" : "HOME"), CleanDirectoryRoot);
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

    /// <param name="directory">The new working directory.</param>
    /// <param name="home">The user's home directory, where each CLI keeps its per-user
    /// configuration folder; <see cref="UserConfigurationMarkers"/> are allowed there.</param>
    /// <param name="top">The last ancestor to check, for tests; null checks every ancestor up to
    /// the root, as wip does.</param>
    internal static void RequireCleanAncestors(DirectoryInfo directory, string? home, string? top = null)
    {
        var homePath = NormalizedPath(home);
        var topPath = NormalizedPath(top);
        for (var current = directory.Parent; current is not null; current = current.Parent)
        {
            var currentPath = Path.TrimEndingDirectorySeparator(current.FullName);
            var isHome = homePath is not null && string.Equals(currentPath, homePath, PathComparison);
            foreach (var marker in ContextMarkers)
            {
                if (isHome && UserConfigurationMarkers.Contains(marker))
                {
                    continue;
                }

                var candidate = Path.Combine(current.FullName, marker);
                if (File.Exists(candidate) || Directory.Exists(candidate))
                {
                    throw new WipException(
                        $"The temp folder '{directory.Parent!.FullName}' is inside a directory with '{marker}', " +
                        "which an AI CLI would read as context. Point TMPDIR (on Windows TMP, or TEMP when " +
                        "TMP is not set) at a folder outside any repository.");
                }
            }

            if (topPath is not null && string.Equals(currentPath, topPath, PathComparison))
            {
                break;
            }
        }
    }

    private static StringComparison PathComparison =>
        OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;

    /// <remarks>On Windows <see cref="Path.GetFullPath(string)"/> also expands 8.3 short names
    /// (as does <see cref="DirectoryInfo"/>), so a TEMP and a USERPROFILE that name the profile
    /// in different forms still compare equal.</remarks>
    private static string? NormalizedPath(string? path) =>
        string.IsNullOrEmpty(path) ? null : Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));

    private string FailureMessage(CliProcessResult result)
    {
        if (UnsupportedOption().IsMatch(result.StderrHead))
        {
            return $"{DisplayName} CLI rejected an option wip passes; this version is not supported by wip";
        }

        return $"{DisplayName} exited with code {result.ExitCode} without an answer. Check that " +
               $"`{SearchName}` works on its own; if you are not signed in, run `{LoginCommand}`.";
    }

    /// <summary>A registry key (<c>HKLM\...</c>, <c>HKCU\...</c>) on Windows; otherwise a file or
    /// folder. A registry name on another OS never exists.</summary>
    private static bool ManagedSourceExists(string source)
    {
        var hive = source.StartsWith(@"HKLM\", StringComparison.Ordinal) ? "HKLM"
            : source.StartsWith(@"HKCU\", StringComparison.Ordinal) ? "HKCU"
            : null;
        if (hive is null)
        {
            return File.Exists(source) || Directory.Exists(source);
        }

        if (!OperatingSystem.IsWindows())
        {
            return false;
        }

        var root = hive == "HKLM" ? Registry.LocalMachine : Registry.CurrentUser;
        try
        {
            using var key = root.OpenSubKey(source[5..]);
            return key is not null;
        }
        catch (Exception exception) when (exception is System.Security.SecurityException or UnauthorizedAccessException)
        {
            // A policy key wip may not read is still a policy the CLI may apply.
            return true;
        }
    }

    [GeneratedRegex(@"unknown (option|argument)|unexpected argument|unrecognized (option|argument)",
        RegexOptions.IgnoreCase)]
    private static partial Regex UnsupportedOption();
}
