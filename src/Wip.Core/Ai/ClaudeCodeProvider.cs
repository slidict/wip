using System.Text.Json;
using System.Text.RegularExpressions;

namespace Wip.Ai;

/// <summary>
/// Runs the Claude Code CLI non-interactively (<c>claude -p</c>) with every tool removed and
/// the prompt on stdin.
/// </summary>
/// <remarks>
/// <para>
/// <c>--tools ""</c> removes the built-in tools; <c>--strict-mcp-config</c> with an empty
/// <c>--mcp-config</c> loads no MCP server, and <c>--disallowedTools mcp__*</c> denies any that
/// appear anyway. <c>dontAsk</c> with <c>--permission-prompts none</c> denies anything that would
/// ask. <c>--safe-mode</c> and <c>--restricted</c> drop user and project customizations.
/// <c>--bare</c> is not used: it also turns off the stored sign-in wip relies on.
/// </para>
/// <para>
/// Administrator-managed settings and the hooks of managed plugins still apply under these
/// flags, which is why <see cref="CliAiProvider.Prepare"/> refuses while managed configuration
/// is present.
/// </para>
/// </remarks>
public sealed partial class ClaudeCodeProvider : CliAiProvider
{
    /// <summary>
    /// No version is confirmed yet: running it with a real sign-in, to see the tool list the
    /// model actually receives under these flags, has not been done. Until it is, the claude
    /// provider refuses to run.
    /// </summary>
    internal static readonly IReadOnlySet<string> Confirmed = new HashSet<string>(StringComparer.Ordinal);

    private static readonly string[] Argv =
    [
        "-p", "--input-format", "text", "--output-format", "json",
        "--safe-mode", "--restricted", "--disable-slash-commands", "--no-chrome",
        "--no-session-persistence", "--permission-mode", "dontAsk",
        "--permission-prompts", "none", "--strict-mcp-config",
        "--mcp-config", "{\"mcpServers\":{}}", "--disallowedTools", "mcp__*",
        "--tools", "",
    ];

    public ClaudeCodeProvider(
        IReadOnlySet<string>? confirmedVersions = null,
        Func<string, string?>? environment = null,
        Func<string, string?>? resolveExecutable = null,
        Func<string, bool>? configurationExists = null)
        : base(confirmedVersions, environment, resolveExecutable, configurationExists)
    {
    }

    public override AiProviderKind Kind => AiProviderKind.Claude;
    public override string DisplayName => "Claude Code";
    public override string ServiceName => "Anthropic, through the Claude Code CLI";
    public override string LoginCommand => "claude auth login";
    public override IReadOnlyList<string> Arguments => Argv;
    protected override string ExecutableName => "claude";
    protected override IReadOnlySet<string> DefaultConfirmedVersions => Confirmed;
    protected override IReadOnlyList<string> ProviderEnvironment { get; } = ["CLAUDE_CONFIG_DIR", "NODE_EXTRA_CA_CERTS"];
    protected override Regex VersionLine => VersionLinePattern();

    /// <summary>
    /// The managed-settings folders, plus the other places Claude Code reads managed policy
    /// from: the Windows policy registry keys, the macOS managed-preferences files (device-level
    /// and per-user), and, under WSL, the Windows folder through <c>/mnt/c</c>.
    /// </summary>
    protected internal override IReadOnlyList<string> ManagedConfigurationSources
    {
        get
        {
            if (OperatingSystem.IsWindows())
            {
                return
                [
                    Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "ClaudeCode"),
                    Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "ClaudeCode"),
                    @"HKLM\SOFTWARE\Policies\ClaudeCode",
                    @"HKCU\SOFTWARE\Policies\ClaudeCode",
                ];
            }

            if (OperatingSystem.IsMacOS())
            {
                return
                [
                    "/Library/Application Support/ClaudeCode",
                    "/Library/Managed Preferences/com.anthropic.claudecode.plist",
                    Path.Combine("/Library/Managed Preferences", Environment.UserName, "com.anthropic.claudecode.plist"),
                ];
            }

            return ["/etc/claude-code", "/mnt/c/Program Files/ClaudeCode"];
        }
    }

    /// <summary>
    /// Accepts one JSON object with <c>type=result</c>, <c>subtype=success</c>,
    /// <c>is_error=false</c>, a non-empty string <c>result</c>, <c>num_turns</c> the integer 1
    /// and <c>permission_denials</c> an empty array. Anything else fails, an answer that looks
    /// fine included.
    /// </summary>
    internal override string ParseOutput(string stdout)
    {
        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(stdout);
        }
        catch (JsonException exception)
        {
            throw new WipException("Claude Code returned output wip could not parse", exception);
        }

        using (document)
        {
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object ||
                !IsString(root, "type", "result"))
            {
                throw new WipException("Claude Code returned output that is not a result");
            }

            if (root.TryGetProperty("permission_denials", out var denials) &&
                denials.ValueKind == JsonValueKind.Array && denials.GetArrayLength() > 0)
            {
                throw new WipException("Claude Code tried to use a tool; wip discarded the answer");
            }

            if (root.TryGetProperty("num_turns", out var turns) &&
                turns.ValueKind == JsonValueKind.Number && turns.TryGetInt32(out var count) && count > 1)
            {
                throw new WipException("Claude Code took more than one turn, which means it used a tool; wip discarded the answer");
            }

            if (!IsString(root, "subtype", "success") ||
                !root.TryGetProperty("is_error", out var isError) || isError.ValueKind != JsonValueKind.False)
            {
                throw new WipException(
                    $"Claude Code reported an error instead of an answer. Check that `claude` works on its own; " +
                    $"if you are not signed in, run `{LoginCommand}`.");
            }

            // The fields that show the run used no tool must be there in the expected shape: a
            // CLI that renames or reshapes them would otherwise skip the checks above silently.
            if (!root.TryGetProperty("num_turns", out turns) || turns.ValueKind != JsonValueKind.Number ||
                !turns.TryGetInt32(out var turnCount) || turnCount != 1 ||
                !root.TryGetProperty("permission_denials", out denials) ||
                denials.ValueKind != JsonValueKind.Array || denials.GetArrayLength() != 0)
            {
                throw new WipException(
                    "Claude Code returned a result without the one-turn, no-denial record wip checks; " +
                    "wip discarded the answer");
            }

            if (!root.TryGetProperty("result", out var result) || result.ValueKind != JsonValueKind.String ||
                string.IsNullOrWhiteSpace(result.GetString()))
            {
                throw new WipException("Claude Code returned an empty answer");
            }

            return result.GetString()!;
        }
    }

    [GeneratedRegex(@"^(?<version>\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?) \(Claude Code\)$")]
    private static partial Regex VersionLinePattern();

    private static bool IsString(JsonElement element, string name, string expected) =>
        element.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String &&
        value.GetString() == expected;
}
