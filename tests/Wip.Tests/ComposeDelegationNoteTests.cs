namespace Wip.Tests;

/// <summary>
/// <c>docs/wslc-compose-delegation.md</c> cites wip's own code by <c>file:line</c>. Those
/// citations are what a reader follows to decide whether a feature can move to
/// <c>wslc compose</c>, so a citation that drifts to another line silently points at the wrong
/// code. Each one is listed here with the text the cited line must hold, and the note must
/// still contain the citation.
/// </summary>
/// <remarks>
/// The upstream claims in the note are not checked here: they describe a branch of another
/// repository, and are re-read by hand as the note's "How to update" section says.
/// </remarks>
public class ComposeDelegationNoteTests
{
    private const string Note = "docs/wslc-compose-delegation.md";

    public static TheoryData<string, string, int, string> Citations => new()
    {
        { "`ServiceKeys` (`:20`)", "src/Wip.Core/Compose/ComposeFile.cs", 20, "ServiceKeys =" },
        { "`BuildKeys` (`:37`)", "src/Wip.Core/Compose/ComposeFile.cs", 37, "BuildKeys =" },
        { "`SupportedConditions` (`:38`)", "src/Wip.Core/Compose/ComposeFile.cs", 38, "SupportedConditions =" },
        { "`Interpolate` (`:481`)", "src/Wip.Core/Compose/ComposeFile.cs", 481, "object? Interpolate(" },
        { "`Config.cs:269`", "src/Wip.Core/Configuration/Config.cs", 269, "new DotenvLoader(" },
        { "`ComposeBridge.cs:39`", "src/Wip.Core/Compose/ComposeBridge.cs", 39, "string FilePath(" },
        { "`Program.cs:520`", "src/Wip.Cli/Program.cs", 520, "Simple(\"ps\"" },
        { "`:524`", "src/Wip.Cli/Program.cs", 524, "Simple(\"stop\"" },
        { "`:527`", "src/Wip.Cli/Program.cs", 527, "Simple(\"restart\"" },
        { "`Program.cs:670`", "src/Wip.Cli/Program.cs", 670, "new Command(\"build\"" },
        { "`Program.cs:705`", "src/Wip.Cli/Program.cs", 705, "\"up\"," },
        { "`:744`", "src/Wip.Cli/Program.cs", 744, "new Command(\"down\"" },
        { "`:760`", "src/Wip.Cli/Program.cs", 760, "new Command(\"exec\"" },
        { "`Program.cs:780`", "src/Wip.Cli/Program.cs", 780, "new Command(\"run\"" },
        { "`Program.cs:806`", "src/Wip.Cli/Program.cs", 806, "new Command(\"logs\"" },
    };

    [Theory]
    [MemberData(nameof(Citations))]
    public void CitedLineHoldsTheCitedCode(string citation, string path, int line, string expected)
    {
        var root = RepositoryRoot();
        var note = File.ReadAllText(Path.Combine(root, Note));
        Assert.Contains(citation, note, StringComparison.Ordinal);

        var lines = File.ReadAllLines(Path.Combine(root, path));
        Assert.True(lines.Length >= line, $"{path} has {lines.Length} lines, but {Note} cites line {line}.");
        Assert.True(
            lines[line - 1].Contains(expected, StringComparison.Ordinal),
            $"{Note} cites {path}:{line} for `{expected}`, but that line is: {lines[line - 1].Trim()}");
    }

    /// <summary>
    /// Walks up to the directory holding <c>wip.slnx</c>, the shape the other repository-wide
    /// tests use to find the root.
    /// </summary>
    private static string RepositoryRoot()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null)
        {
            if (File.Exists(Path.Combine(directory.FullName, "wip.slnx"))) return directory.FullName;
            directory = directory.Parent;
        }

        throw new DirectoryNotFoundException($"Could not find wip.slnx walking up from {AppContext.BaseDirectory}");
    }
}
