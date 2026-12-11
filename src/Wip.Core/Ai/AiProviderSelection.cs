namespace Wip.Ai;

/// <summary>The AI back ends <c>wip help --ai</c>, <c>wip init --ai</c> and <c>wip doctor</c> can use.</summary>
public enum AiProviderKind
{
    /// <summary>An OpenAI-compatible HTTP server (<see cref="LocalAiProvider"/>), the default.</summary>
    OpenAiCompatible,

    /// <summary>The Claude Code CLI (<see cref="ClaudeCodeProvider"/>).</summary>
    Claude,

    /// <summary>The Codex CLI (<see cref="CodexProvider"/>).</summary>
    Codex,
}

/// <summary>
/// Settles which provider a command uses: <c>--ai-provider</c>, then
/// <see cref="EnvironmentVariable"/>, then <see cref="AiProviderKind.OpenAiCompatible"/>.
/// wip.yml has no key for it on purpose: <c>init</c> runs before there is a wip.yml, and
/// <c>help</c> works without one.
/// </summary>
public static class AiProviderSelection
{
    public const string EnvironmentVariable = "WIP_AI_PROVIDER";
    public const string OptionName = "--ai-provider";

    private static readonly (string Name, AiProviderKind Kind)[] Names =
    [
        ("openai-compatible", AiProviderKind.OpenAiCompatible),
        ("claude", AiProviderKind.Claude),
        ("codex", AiProviderKind.Codex),
    ];

    /// <summary>The accepted values, in the order help text lists them.</summary>
    public static IReadOnlyList<string> ValueNames { get; } = Names.Select(entry => entry.Name).ToArray();

    /// <summary>
    /// Resolves the provider. An empty or whitespace-only environment value counts as unset; an
    /// unknown value, from either source, is an error rather than a silent fallback, so a typo
    /// never sends a prompt somewhere the user did not choose.
    /// </summary>
    public static AiProviderKind Resolve(string? option, string? environmentValue)
    {
        if (option is not null)
        {
            return Parse(option, OptionName);
        }

        return string.IsNullOrWhiteSpace(environmentValue)
            ? AiProviderKind.OpenAiCompatible
            : Parse(environmentValue.Trim(), EnvironmentVariable);
    }

    /// <summary>Resolves against the process environment.</summary>
    public static AiProviderKind Resolve(string? option) =>
        Resolve(option, Environment.GetEnvironmentVariable(EnvironmentVariable));

    public static string NameOf(AiProviderKind kind) => Names.Single(entry => entry.Kind == kind).Name;

    private static AiProviderKind Parse(string value, string source)
    {
        foreach (var (name, kind) in Names)
        {
            if (string.Equals(value, name, StringComparison.Ordinal))
            {
                return kind;
            }
        }

        // Echoed for the user to spot a typo, with control characters replaced so a value from
        // the environment cannot forge a second log line.
        var shown = new string(value.Take(40).Select(character => char.IsControl(character) ? '?' : character).ToArray());
        throw new WipException(
            $"Unknown AI provider '{shown}' from {source}; use one of: {string.Join(", ", ValueNames)}");
    }
}
