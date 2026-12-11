using System.Text.Json;
using System.Text.RegularExpressions;

namespace Wip.Ai;

/// <summary>
/// Runs the Codex CLI non-interactively (<c>codex exec</c>) in a read-only sandbox with its
/// tools disabled and the prompt on stdin (the trailing <c>-</c>).
/// </summary>
/// <remarks>
/// <para>
/// A read-only sandbox still lets the model run read commands, so the shell tool is disabled as
/// well, together with apps, plugins, hooks, sub-agents, memories, web search, MCP servers and
/// the permission-request tool. <c>approval_policy="never"</c> goes through <c>-c</c> because
/// <c>exec</c> does not take the root <c>-a</c>.
/// </para>
/// <para>
/// Codex has no option that turns off every model tool: some are added from the model's own
/// settings. That is why no version is confirmed and the codex provider refuses to run. The
/// output check below still rejects any event that is not the model's own message, but that
/// can only discard an answer after a tool ran, never stop it running.
/// </para>
/// </remarks>
public sealed partial class CodexProvider : CliAiProvider
{
    internal const long MaxLineBytes = 2 * 1024 * 1024;

    /// <summary>Empty: see the remarks on <see cref="CodexProvider"/>.</summary>
    internal static readonly IReadOnlySet<string> Confirmed = new HashSet<string>(StringComparer.Ordinal);

    private static readonly string[] Argv =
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

    /// <summary>Item types that are the model's own output. An <c>error</c> item fails the run as
    /// an error; every other item is a tool or an action (commands, file changes, MCP calls, web
    /// search, plans) and fails it as tool use.</summary>
    private static readonly HashSet<string> MessageItems = new(StringComparer.Ordinal) { "agent_message", "reasoning" };

    public CodexProvider(
        IReadOnlySet<string>? confirmedVersions = null,
        Func<string, string?>? environment = null,
        Func<string, string?>? resolveExecutable = null,
        Func<string, bool>? configurationExists = null)
        : base(confirmedVersions, environment, resolveExecutable, configurationExists)
    {
    }

    public override AiProviderKind Kind => AiProviderKind.Codex;
    public override string DisplayName => "Codex";
    public override string ServiceName => "OpenAI, through the Codex CLI";
    public override string LoginCommand => "codex login";
    public override IReadOnlyList<string> Arguments => Argv;
    protected override string ExecutableName => "codex";
    protected override IReadOnlySet<string> DefaultConfirmedVersions => Confirmed;
    protected override IReadOnlyList<string> ProviderEnvironment { get; } = ["CODEX_HOME", "CODEX_CA_CERTIFICATE"];
    protected override long? StdoutMaxLineBytes => MaxLineBytes;
    protected override Regex VersionLine => VersionLinePattern();

    /// <summary>The system configuration folder (managed configuration and requirements), and on
    /// macOS also the managed-preferences file an MDM profile installs.</summary>
    protected internal override IReadOnlyList<string> ManagedConfigurationSources
    {
        get
        {
            if (OperatingSystem.IsWindows())
            {
                return [Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "codex")];
            }

            return OperatingSystem.IsMacOS()
                ? ["/etc/codex", "/Library/Managed Preferences/com.openai.codex.plist"]
                : ["/etc/codex"];
        }
    }

    /// <summary>
    /// Accepts JSONL with exactly one turn: one <c>turn.started</c>, then only message items,
    /// then one <c>turn.completed</c> as the last event. The answer is the turn's last completed
    /// <c>agent_message</c>; earlier messages are not joined to it. Any failure, error, tool item
    /// or unknown event fails the whole run.
    /// </summary>
    internal override string ParseOutput(string stdout)
    {
        var turnsStarted = 0;
        var turnCompleted = false;
        string? answer = null;
        foreach (var rawLine in stdout.Split('\n'))
        {
            var line = rawLine.TrimEnd('\r');
            if (line.Length == 0)
            {
                continue;
            }

            if (turnCompleted)
            {
                throw new WipException("Codex wrote events after its turn completed; wip discarded the answer");
            }

            using var document = ParseLine(line);
            var root = document.RootElement;
            var type = root.ValueKind == JsonValueKind.Object &&
                       root.TryGetProperty("type", out var typeElement) && typeElement.ValueKind == JsonValueKind.String
                ? typeElement.GetString()
                : null;
            switch (type)
            {
                case "thread.started" when turnsStarted == 0:
                    break;
                case "turn.started" when turnsStarted == 0:
                    turnsStarted++;
                    break;
                case "item.started" or "item.updated" or "item.completed" when turnsStarted == 1:
                    var text = CheckItem(root);
                    if (type == "item.completed" && text is not null)
                    {
                        answer = text;
                    }

                    break;
                case "turn.completed" when turnsStarted == 1:
                    turnCompleted = true;
                    break;
                case "turn.failed" or "error":
                    throw new WipException(
                        $"Codex reported an error instead of an answer. Check that `codex` works on its own; " +
                        $"if you are not signed in, run `{LoginCommand}`.");
                default:
                    throw new WipException("Codex wrote an event wip does not accept; wip discarded the answer");
            }
        }

        if (!turnCompleted)
        {
            throw new WipException("Codex did not complete its turn");
        }

        return string.IsNullOrWhiteSpace(answer)
            ? throw new WipException("Codex returned an empty answer")
            : answer;
    }

    [GeneratedRegex(@"^codex-cli (?<version>\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)$")]
    private static partial Regex VersionLinePattern();

    private static JsonDocument ParseLine(string line)
    {
        try
        {
            return JsonDocument.Parse(line);
        }
        catch (JsonException exception)
        {
            throw new WipException("Codex returned output wip could not parse", exception);
        }
    }

    /// <summary>Fails on an error or tool item; returns an agent message's text, or null for
    /// reasoning.</summary>
    private static string? CheckItem(JsonElement root)
    {
        if (!root.TryGetProperty("item", out var item) || item.ValueKind != JsonValueKind.Object ||
            !item.TryGetProperty("type", out var itemType) || itemType.ValueKind != JsonValueKind.String)
        {
            throw new WipException("Codex wrote an item wip could not read; wip discarded the answer");
        }

        var kind = itemType.GetString()!;
        if (kind == "error")
        {
            // Codex's own error item (a configuration or model warning, for example): an error,
            // not a tool call, but still not a clean answer.
            throw new WipException(
                "Codex reported an error during its turn; wip discarded the answer. Check that `codex` " +
                "works on its own.");
        }

        if (!MessageItems.Contains(kind))
        {
            throw new WipException("Codex tried to use a tool; wip discarded the answer");
        }

        if (kind != "agent_message")
        {
            return null;
        }

        return item.TryGetProperty("text", out var text) && text.ValueKind == JsonValueKind.String
            ? text.GetString()
            : throw new WipException("Codex wrote a message without text; wip discarded the answer");
    }
}
