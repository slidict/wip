using System.Text.RegularExpressions;

namespace Wip.Tests;

/// <summary>
/// <c>docs/wslc-compose-delegation.md</c> cites wip's own code as <c>`File.cs: code`</c>, where
/// <c>code</c> is text the file under <c>src/</c> holds. Those citations are what a reader
/// follows to decide whether a feature can move to <c>wslc compose</c>, so every citation found
/// in the note is checked: the file must exist exactly once under <c>src/</c> and must still
/// contain the cited text.
/// </summary>
/// <remarks>
/// <para>
/// Citations name code, not line numbers, so moving unrelated code does not break this test;
/// only renaming or removing the cited code does, and then the note is wrong and must change.
/// </para>
/// <para>
/// The upstream claims in the note are not checked here: they describe a branch of another
/// repository, and are re-read by hand as the note's "How to update" section says.
/// </para>
/// </remarks>
public class ComposeDelegationNoteTests
{
    private const string Note = "docs/wslc-compose-delegation.md";

    private static readonly Regex Citation = new(@"`(?<file>[A-Za-z]\w*\.cs): (?<code>[^`]+)`");

    private static readonly Regex LineCitation = new(@"\.cs:\d+|`:\d+`");

    [Fact]
    public void EveryCitationPointsAtCodeThatExists()
    {
        var root = RepositoryRoot();
        var note = ReadNote(root);
        var citations = Citation.Matches(note);

        // The feature map holds well over this many; a regex that matches nothing would
        // otherwise pass vacuously.
        Assert.True(citations.Count >= 10, $"Expected the feature map's citations in {Note}, found {citations.Count}.");

        var sources = SourceFiles(root).ToLookup(path => Path.GetFileName(path), StringComparer.Ordinal);
        var failures = new List<string>();
        foreach (Match citation in citations)
        {
            var file = citation.Groups["file"].Value;
            var code = citation.Groups["code"].Value;
            var candidates = sources[file].ToArray();
            if (candidates.Length != 1)
            {
                failures.Add($"`{file}: {code}`: expected one {file} under src/, found {candidates.Length}");
                continue;
            }

            if (!File.ReadAllText(candidates[0]).Contains(code, StringComparison.Ordinal))
            {
                failures.Add($"`{file}: {code}`: {Path.GetRelativePath(root, candidates[0])} no longer contains that text");
            }
        }

        Assert.True(failures.Count == 0, $"{Note} has stale citations:\n" + string.Join("\n", failures));
    }

    [Fact]
    public void NoteDoesNotCiteLineNumbers()
    {
        var note = ReadNote(RepositoryRoot());
        var match = LineCitation.Match(note);
        Assert.False(
            match.Success,
            $"{Note} cites a line number ({match.Value}); cite code as `File.cs: code` so the test can check it.");
    }

    private static string ReadNote(string root)
    {
        var path = Path.Join(root, Note);
        RejectLink(Path.GetDirectoryName(path)!);
        RejectLink(path);
        return File.ReadAllText(path);
    }

    private static IEnumerable<string> SourceFiles(string root)
    {
        var src = Path.Join(root, "src");
        // Enumeration options only apply to entries below the starting directory.
        RejectLink(src);
        return Directory.EnumerateFiles(src, "*.cs", new EnumerationOptions
        {
            RecurseSubdirectories = true,
            AttributesToSkip = FileAttributes.ReparsePoint,
            IgnoreInaccessible = false,
        });
    }

    private static void RejectLink(string path)
    {
        if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0)
            throw new IOException($"The delegation check cannot follow a link at {path}.");
    }

    [Fact]
    public void LinksCannotSupplyTheNoteOrCitedCode()
    {
        Assert.SkipWhen(OperatingSystem.IsWindows(), "Creating symbolic links can require Windows developer privileges.");
        var temp = Directory.CreateTempSubdirectory("wip-delegation-");
        try
        {
            var root = temp.CreateSubdirectory("repo");
            var outside = temp.CreateSubdirectory("other");
            var file = Path.Join(outside.FullName, "Other.cs");
            File.WriteAllText(file, "class Other {}");

            var src = root.CreateSubdirectory("src");
            File.CreateSymbolicLink(Path.Join(src.FullName, "Linked.cs"), file);
            Directory.CreateSymbolicLink(Path.Join(src.FullName, "linked"), outside.FullName);
            Assert.Empty(SourceFiles(root.FullName));

            root.CreateSubdirectory("docs");
            File.CreateSymbolicLink(Path.Join(root.FullName, Note), file);
            Assert.Throws<IOException>(() => ReadNote(root.FullName));
        }
        finally
        {
            temp.Delete(recursive: true);
        }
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
            if (File.Exists(Path.Join(directory.FullName, "wip.slnx"))) return directory.FullName;
            directory = directory.Parent;
        }

        throw new DirectoryNotFoundException($"Could not find wip.slnx walking up from {AppContext.BaseDirectory}");
    }
}
