using System.ComponentModel;
using System.Diagnostics;
using System.IO.Pipes;
using System.Runtime.InteropServices;

namespace Wip.Ai;

/// <summary>
/// Stops what an AI CLI leaves behind when a run is abandoned: descendants still running after
/// the CLI itself has exited. Killing the CLI's process tree finds descendants only while the CLI
/// is alive; once it has exited, they can no longer be reached from it.
/// </summary>
/// <remarks>
/// <list type="bullet">
///   <item>Windows: the CLI is put in a Job object right after it starts, and <see cref="Kill"/>
///   ends every process in the job. A process the CLI starts before that assignment is not in
///   the job.</item>
///   <item>Linux: <see cref="Kill"/> finds, through <c>/proc</c>, every other process that still
///   holds one of the run's pipes (the ones that keep wip waiting), and kills each with its
///   tree.</item>
///   <item>Other systems: nothing beyond the process-tree kill.</item>
/// </list>
/// </remarks>
internal sealed partial class CliLeftovers : IDisposable
{
    private nint job;
    private readonly HashSet<string> pipes;

    private CliLeftovers(nint job, HashSet<string> pipes)
    {
        this.job = job;
        this.pipes = pipes;
    }

    /// <summary>Starts tracking a just-started CLI. Never throws: tracking is a cleanup aid, and a
    /// run without it behaves as before.</summary>
    internal static CliLeftovers Track(Process process)
    {
        if (OperatingSystem.IsWindows())
        {
            return new CliLeftovers(CreateJobFor(process), []);
        }

        return new CliLeftovers(0, OperatingSystem.IsLinux() ? PipeIds(process) : []);
    }

    /// <summary>Kills the tracked leftovers. Safe to call when there are none.</summary>
    internal void Kill()
    {
        if (job != 0)
        {
            TerminateJobObject(job, 1);
        }

        foreach (var pid in PipeHolders())
        {
            try
            {
                using var holder = Process.GetProcessById(pid);
                holder.Kill(entireProcessTree: true);
            }
            catch (Exception exception) when (exception is ArgumentException or InvalidOperationException
                                                  or Win32Exception or NotSupportedException
                                                  or AggregateException)
            {
                // Already gone, or a descendant wip may not signal.
            }
        }
    }

    public void Dispose()
    {
        if (job != 0)
        {
            CloseHandle(job);
            job = 0;
        }
    }

    /// <summary>Other processes holding one of the run's pipes (Linux only).</summary>
    internal IReadOnlyList<int> PipeHolders()
    {
        if (pipes.Count == 0)
        {
            return [];
        }

        var holders = new List<int>();
        IEnumerable<string> entries;
        try
        {
            entries = Directory.EnumerateDirectories("/proc");
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            return [];
        }

        foreach (var entry in entries)
        {
            if (!int.TryParse(Path.GetFileName(entry), out var pid) || pid == Environment.ProcessId)
            {
                continue;
            }

            try
            {
                if (Directory.EnumerateFileSystemEntries(Path.Combine(entry, "fd"))
                    .Any(descriptor => new FileInfo(descriptor).LinkTarget is { } target && pipes.Contains(target)))
                {
                    holders.Add(pid);
                }
            }
            catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
            {
                // Gone, or another user's process: it cannot hold a pipe of this run.
            }
        }

        return holders;
    }

    /// <summary>The <c>pipe:[inode]</c> names of the run's stdin, stdout and stderr pipes, as
    /// <c>/proc/*/fd</c> shows them.</summary>
    private static HashSet<string> PipeIds(Process process)
    {
        var ids = new HashSet<string>(StringComparer.Ordinal);
        try
        {
            foreach (var stream in new[]
                     {
                         process.StandardInput.BaseStream, process.StandardOutput.BaseStream,
                         process.StandardError.BaseStream,
                     })
            {
                if (stream is PipeStream pipe &&
                    new FileInfo($"/proc/self/fd/{pipe.SafePipeHandle.DangerousGetHandle()}").LinkTarget is
                        { } target &&
                    target.StartsWith("pipe:", StringComparison.Ordinal))
                {
                    ids.Add(target);
                }
            }
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException
                                              or InvalidOperationException or ObjectDisposedException)
        {
        }

        return ids;
    }

    private static nint CreateJobFor(Process process)
    {
        try
        {
            var created = CreateJobObject(0, 0);
            if (created == 0)
            {
                return 0;
            }

            if (AssignProcessToJobObject(created, process.Handle))
            {
                return created;
            }

            CloseHandle(created);
        }
        catch (Exception exception) when (exception is InvalidOperationException or Win32Exception
                                              or NotSupportedException)
        {
        }

        return 0;
    }

    [LibraryImport("kernel32.dll", EntryPoint = "CreateJobObjectW", SetLastError = true)]
    private static partial nint CreateJobObject(nint attributes, nint name);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool AssignProcessToJobObject(nint job, nint process);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool TerminateJobObject(nint job, uint exitCode);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool CloseHandle(nint handle);
}
