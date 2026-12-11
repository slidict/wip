using System.ComponentModel;
using System.Diagnostics;
using System.Text;

namespace Wip.Ai;

/// <summary>What one run of an AI CLI produced. <see cref="StderrHead"/> is kept only to classify
/// a failure; wip never prints it, since a CLI's diagnostics can quote the prompt.</summary>
internal sealed record CliProcessResult(int ExitCode, string Stdout, string StderrHead);

/// <summary>Everything one run of an AI CLI needs. Arguments go through
/// <see cref="ProcessStartInfo.ArgumentList"/> one element at a time, never through a shell.</summary>
internal sealed record CliProcessRequest(
    string FileName,
    IReadOnlyList<string> Arguments,
    string? StandardInput,
    IReadOnlyDictionary<string, string> Environment,
    string WorkingDirectory,
    TimeSpan Timeout,
    long StdoutMaxBytes,
    long? StdoutMaxLineBytes = null,
    TimeSpan? PipeDrainGrace = null);

/// <summary>Thrown when a CLI writes more than the request allows; the run is abandoned.</summary>
internal sealed class CliOutputTooLargeException(string message) : WipException(message);

/// <summary>Thrown when the deadline passes before the CLI finishes.</summary>
internal sealed class CliTimeoutException(string message) : WipException(message);

/// <summary>Thrown when the executable exists but the OS refuses to start it.</summary>
internal sealed class CliStartException(string message, Exception inner) : WipException(message, inner);

/// <summary>
/// Runs an AI CLI with stdin, stdout and stderr handled concurrently, so a child that fills one
/// pipe while wip waits on another cannot deadlock. Byte limits apply while reading, before
/// anything is held in memory. On timeout, caller cancellation, oversized output or a child that
/// exits but leaves its pipes open, the process tree is killed, then the descendants left behind
/// (see <see cref="CliLeftovers"/> for what each OS covers), and the pipes are closed; partial
/// output is never returned.
/// </summary>
internal static class CliProcessRunner
{
    internal const int StderrKeepBytes = 4 * 1024;

    /// <summary>How long the pipes may stay open once the process itself has exited — long
    /// enough to drain what it wrote, short enough that a grandchild holding the pipe open cannot
    /// keep wip waiting.</summary>
    internal static readonly TimeSpan DefaultPipeDrainGrace = TimeSpan.FromSeconds(5);

    public static CliProcessResult Run(CliProcessRequest request, CancellationToken cancellationToken) =>
        RunAsync(request, cancellationToken).GetAwaiter().GetResult();

    private static async Task<CliProcessResult> RunAsync(CliProcessRequest request, CancellationToken cancellationToken)
    {
        var startInfo = new ProcessStartInfo(request.FileName)
        {
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
            WorkingDirectory = request.WorkingDirectory,
        };
        foreach (var argument in request.Arguments)
        {
            startInfo.ArgumentList.Add(argument);
        }

        // ProcessStartInfo starts from a copy of wip's own environment; the child gets only what
        // the provider listed.
        startInfo.Environment.Clear();
        foreach (var (name, value) in request.Environment)
        {
            startInfo.Environment[name] = value;
        }

        cancellationToken.ThrowIfCancellationRequested();
        Process process;
        try
        {
            process = Process.Start(startInfo) ?? throw new InvalidOperationException("no process");
        }
        catch (Exception exception) when (exception is Win32Exception or InvalidOperationException)
        {
            throw new CliStartException(
                $"'{request.FileName}' was found but could not be started. Check that it is an " +
                "executable for this system and that you have permission to run it.", exception);
        }

        using (process)
        using (var leftovers = CliLeftovers.Track(process))
        using (var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken))
        {
            deadline.CancelAfter(request.Timeout);
            var stdin = WriteInputAsync(process.StandardInput.BaseStream, request.StandardInput, deadline.Token);
            var stdout = ReadLimitedAsync(process.StandardOutput.BaseStream, request.StdoutMaxBytes,
                request.StdoutMaxLineBytes, deadline.Token);
            var stderr = ReadHeadAsync(process.StandardError.BaseStream, deadline.Token);
            var completed = false;
            try
            {
                // Wait for the exit, but stop at once if a reader fails first: a child blocked on
                // a pipe wip stopped reading (output over the limit) would otherwise never exit.
                var exit = process.WaitForExitAsync(deadline.Token);
                var pending = new List<Task> { exit, stdout, stderr };
                while (!exit.IsCompleted)
                {
                    var finished = await Task.WhenAny(pending);
                    await finished;
                    pending.Remove(finished);
                }

                await exit;

                // The stdin write is inside the same grace: a descendant that inherited stdin and
                // never reads it would otherwise block the write, and wip, with no deadline.
                var pipes = Task.WhenAll(stdout, stderr, stdin);
                if (await Task.WhenAny(pipes, Task.Delay(request.PipeDrainGrace ?? DefaultPipeDrainGrace, deadline.Token)) != pipes)
                {
                    deadline.Token.ThrowIfCancellationRequested();
                    throw new WipException(
                        $"'{Path.GetFileName(request.FileName)}' exited but left its input or output open; wip stopped waiting");
                }

                await pipes;
                completed = true;
                return new CliProcessResult(process.ExitCode, Encoding.UTF8.GetString(await stdout), await stderr);
            }
            catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
            {
                throw new CliTimeoutException(
                    $"'{Path.GetFileName(request.FileName)}' did not finish within {request.Timeout.TotalSeconds:0} seconds");
            }
            finally
            {
                if (!completed)
                {
                    Terminate(process, leftovers);
                    Observe(stdin, stdout, stderr);
                }
                else
                {
                    ClosePipes(process);
                }
            }
        }
    }

    private static async Task WriteInputAsync(Stream input, string? text, CancellationToken cancellationToken)
    {
        try
        {
            if (!string.IsNullOrEmpty(text))
            {
                // UTF-8 without a byte order mark, so the first character the CLI reads is the
                // prompt's own.
                var bytes = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false).GetBytes(text);
                await input.WriteAsync(bytes, cancellationToken);
                await input.FlushAsync(cancellationToken);
            }
        }
        catch (IOException)
        {
            // The child closed its stdin early (it exited, or never reads). Its exit code and
            // output decide the result.
        }
        finally
        {
            try
            {
                input.Dispose();
            }
            catch (IOException)
            {
            }
        }
    }

    private static async Task<byte[]> ReadLimitedAsync(
        Stream stream, long maxBytes, long? maxLineBytes, CancellationToken cancellationToken)
    {
        using var buffer = new MemoryStream();
        var chunk = new byte[16 * 1024];
        long lineBytes = 0;
        int count;
        while ((count = await stream.ReadAsync(chunk, cancellationToken)) > 0)
        {
            if (buffer.Length + count > maxBytes)
            {
                throw new CliOutputTooLargeException($"The AI CLI wrote more than the {maxBytes}-byte output limit");
            }

            if (maxLineBytes is long lineLimit)
            {
                for (var index = 0; index < count; index++)
                {
                    lineBytes = chunk[index] == (byte)'\n' ? 0 : lineBytes + 1;
                    if (lineBytes > lineLimit)
                    {
                        throw new CliOutputTooLargeException(
                            $"The AI CLI wrote a line longer than the {lineLimit}-byte limit");
                    }
                }
            }

            buffer.Write(chunk, 0, count);
        }

        return buffer.ToArray();
    }

    /// <summary>Reads stderr to the end so the child never blocks on it, keeping only the head.</summary>
    private static async Task<string> ReadHeadAsync(Stream stream, CancellationToken cancellationToken)
    {
        var kept = new byte[StderrKeepBytes];
        var keptCount = 0;
        var chunk = new byte[4 * 1024];
        int count;
        while ((count = await stream.ReadAsync(chunk, cancellationToken)) > 0)
        {
            var take = Math.Min(count, kept.Length - keptCount);
            Array.Copy(chunk, 0, kept, keptCount, take);
            keptCount += take;
        }

        return Encoding.UTF8.GetString(kept, 0, keptCount);
    }

    private static void Terminate(Process process, CliLeftovers leftovers)
    {
        try
        {
            if (!process.HasExited)
            {
                process.Kill(entireProcessTree: true);
            }
        }
        catch (Exception exception) when (exception is InvalidOperationException or Win32Exception
                                              or NotSupportedException or AggregateException)
        {
            // Already gone, or not ours to kill any more. AggregateException: a descendant wip may
            // not signal; this runs in a finally, so throwing would hide the run's own error.
        }

        try
        {
            process.WaitForExit(TimeSpan.FromSeconds(5));
        }
        catch (Exception exception) when (exception is InvalidOperationException or SystemException)
        {
        }

        // Once the CLI has exited, its tree can no longer be found from it: stop what it left.
        leftovers.Kill();

        // Closing our ends unblocks any read still waiting on a pipe a surviving grandchild holds.
        ClosePipes(process);
    }

    /// <summary>Closes wip's ends of the pipes. <see cref="Process.Dispose()"/> leaves streams the
    /// caller has used open, so without this each run would hold its pipe handles until
    /// finalization.</summary>
    private static void ClosePipes(Process process)
    {
        foreach (var close in new Action[]
                 {
                     () => process.StandardOutput.BaseStream.Dispose(),
                     () => process.StandardError.BaseStream.Dispose(),
                     () => process.StandardInput.BaseStream.Dispose(),
                 })
        {
            try
            {
                close();
            }
            catch (Exception exception) when (exception is IOException or InvalidOperationException or ObjectDisposedException)
            {
            }
        }
    }

    /// <summary>Marks the abandoned I/O tasks' exceptions as observed.</summary>
    private static void Observe(params Task[] tasks)
    {
        foreach (var task in tasks)
        {
            _ = task.ContinueWith(
                static finished => _ = finished.Exception, CancellationToken.None,
                TaskContinuationOptions.OnlyOnFaulted, TaskScheduler.Default);
        }
    }
}
