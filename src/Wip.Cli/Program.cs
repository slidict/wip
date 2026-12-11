using System.CommandLine;
using Wip.Ai;
using Wip.Configuration;
using Wip.Diagnostics;
using Wip.Security;

namespace Wip.Cli;

internal static class Program
{
    internal static int Main(string[] args)
    {
        if (UpdateNotifier.IsRefreshHelperInvocation)
        {
            UpdateNotifier.RefreshCache();
            return 0;
        }

        // Reading the cache and starting a detached refresh perform no network I/O here, so
        // update discovery cannot hold up the command the user actually requested.
        UpdateNotifier.NotifyIfAvailable();

        var root = BuildRoot();

        // System.CommandLine installs its own top-level handler that prints a raw stack
        // trace. wip reports failures as a one-line message, so that handler is turned off
        // and the exceptions are caught here instead.
        var invocation = new InvocationConfiguration { EnableDefaultExceptionHandler = false };

        return Report(() => Parse(root, args).Invoke(invocation));
    }

    /// <summary>
    /// Runs the command and turns wip's own failures into a one-line message and an exit code.
    /// Any other exception is a defect and still leaves with its stack trace.
    /// </summary>
    internal static int Report(Func<int> command)
    {
        try
        {
            return command();
        }
        catch (ExitException exit)
        {
            return exit.Code;
        }
        catch (WipException exception)
        {
            // A WipException subclass is not rebuilt by ScanEngine.Run, so its message lacks the
            // stop failure and only Data carries it. The scan's own failure is logged first, the
            // order ScanEngine uses when it can rebuild the message.
            Log.Error(exception.Message);
            LogStopError(exception);
            return 1;
        }
        catch (Exception exception)
        {
            LogStopError(exception);
            throw;
        }
    }

    /// <summary>
    /// Logs the sandbox stop failure that <see cref="ScanEngine"/> leaves in
    /// <see cref="Exception.Data"/> when it cannot rebuild the exception, so the operator learns
    /// the scanner may still be running.
    /// </summary>
    private static void LogStopError(Exception exception)
    {
        // Data is null-safe because a derived type may override it away, and an exception thrown
        // here would replace the failure this handler exists to report.
        if (exception.Data?[ScanEngine.StopErrorKey] is string { Length: > 0 } stopError)
        {
            // The text comes from the sandbox backend, so it is escaped with the same helper as
            // the operator-facing StopError line. Escaped unconditionally, unlike a scan report:
            // a report piped to a file has to stay byte-exact, while this line has no such
            // consumer, and redirecting still reaches a terminal through `2>&1 | tee`. The
            // newline goes first because the helper keeps it, and one would forge a second line.
            var escaped = new StringWriter();
            CliContext.WriteSecurityReport(escaped, stopError.Replace("\n", "\\n"), isOutputRedirected: false);
            Log.Error($"sandbox stop also failed, so the scanner may still be running: {escaped}");
        }
    }

    /// <summary>
    /// Routes an unrecognised first word to <c>dispatch</c>, so a name defined under
    /// <c>commands:</c> in wip.yml runs as <c>wip test</c> and not only as
    /// <c>wip dispatch test</c>.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Both the decision and the rewrite avoid reading argv positionally, because argv
    /// cannot be interpreted without knowing each option's arity. Deciding comes from a real
    /// parse. Rewriting prepends rather than inserting: searching argv for the unmatched
    /// token finds the wrong occurrence when an option value happens to equal it, so
    /// <c>wip --config test test</c> would have turned into <c>--config dispatch</c> and
    /// swallowed the command. Prepending is safe because recursive options are
    /// position-independent, so they parse identically after <c>dispatch</c>.
    /// </para>
    /// <para>
    /// The Ruby CLI needed a second rewrite here, reordering global options so that
    /// <c>wip --config x up</c> reached Thor as <c>wip up --config x</c>. System.CommandLine's
    /// recursive options are already position-independent, so that half is simply gone.
    /// </para>
    /// </remarks>
    internal static ParseResult Parse(RootCommand root, string[] args)
    {
        var parsed = root.Parse(args);

        // A matched subcommand, or nothing left over, means there is no custom name to route.
        if (!ReferenceEquals(parsed.CommandResult.Command, root) || parsed.UnmatchedTokens.Count == 0)
        {
            return parsed;
        }

        // An unrecognised option is a usage error, not a command name; leave it to report
        // itself rather than dragging it into `dispatch`.
        if (parsed.UnmatchedTokens[0].StartsWith('-'))
        {
            return parsed;
        }

        return root.Parse([.. new[] { "dispatch" }.Concat(args)]);
    }

    /// <summary>Builds the command tree. Internal so <see cref="Parse"/> can be tested against it.</summary>
    internal static RootCommand BuildRoot()
    {
        var configOption = new Option<string?>("--config") { Description = "Path to wip.yml", Recursive = true };
        var envFileOption = new Option<string?>("--env-file")
        {
            Description = "Path to a dotenv file (default: .env next to wip.yml)",
            Recursive = true,
        };
        var debugOption = new Option<bool>("--debug")
        {
            Description = "Print progress and timing for each step",
            Recursive = true,
        };
        var debugLogOption = new Option<string?>("--debug-log")
        {
            Description = "Where --debug snapshots go: a file path, or \"-\" for inline",
            Recursive = true,
        };
        var quietOption = new Option<bool>("--quiet", "-q")
        {
            Description =
                "Hold back a shelled-out command's own output and print it only if that " +
                "command fails (--debug's own lines are unaffected)",
            Recursive = true,
        };

        var root = new RootCommand("A developer-friendly CLI wrapper for Microsoft WSLC.")
        {
            configOption,
            envFileOption,
            debugOption,
            debugLogOption,
            quietOption,
        };

        // RootCommand ships a --version of its own, which short-circuits parsing to print the
        // bare assembly version — a different answer, in a different shape and a different
        // language, to the question `wip version` already answers. Replacing it with a plain
        // flag routed to the same method is what keeps the two spellings from drifting.
        var versionOption = new Option<bool>("--version")
        {
            Description = "Show wip and WSLC versions, the same as `wip version`",
        };
        foreach (var builtIn in root.Options.OfType<VersionOption>().ToArray())
        {
            root.Options.Remove(builtIn);
        }

        root.Options.Add(versionOption);

        CliContext Context(ParseResult parsed) => new(new CliOptions(
            parsed.GetValue(configOption),
            parsed.GetValue(envFileOption),
            parsed.GetValue(debugOption),
            parsed.GetValue(debugLogOption),
            parsed.GetValue(quietOption)));

        // Package managers may validate an installation by launching the executable without
        // arguments. Re-parsing "--help" against this same root reuses its current command
        // tree, and invoking that with the caller's own InvocationConfiguration (rather than a
        // freshly built one) keeps this correct for direct callers of BuildRoot(), not just the
        // Main wrapper: it's the same root, and captured output/exit codes come through as-is.
        root.SetAction(parsed => parsed.GetValue(versionOption)
            ? Context(parsed).Version()
            : root.Parse(["--help"]).Invoke(parsed.InvocationConfiguration));

        void AddVersionValidator(Command command)
        {
            command.Validators.Add(commandResult =>
            {
                if (commandResult.GetValue(versionOption))
                {
                    commandResult.AddError("--version cannot be combined with a subcommand.");
                }
            });

            foreach (var subcommand in command.Subcommands)
            {
                AddVersionValidator(subcommand);
            }
        }

        foreach (var command in BuildCommands(Context))
        {
            AddVersionValidator(command);
            root.Subcommands.Add(command);
        }

        return root;
    }

    /// <summary>
    /// The security scan group. A sandbox and its internal network stay declared in wip.yml,
    /// so this command selects a tool and a target rather than describing an environment:
    /// the boundary is the configuration's, not the command line's, which is what keeps it
    /// out of reach of whatever is being scanned.
    /// </summary>
    private static Command Security(Func<ParseResult, CliContext> context)
    {
        var security = new Command("security", "Run a built-in diagnostic tool inside an isolated sandbox");

        var tools = new Command("tools", "List the diagnostic tools compiled into this build");
        tools.SetAction(parsed => context(parsed).SecurityTools());
        security.Subcommands.Add(tools);

        var sandboxName = new Argument<string>("sandbox")
        {
            Description = "Sandbox declared in wip.yml, which must declare an internal network",
        };
        // Required rather than defaulted: exactly one tool per run is the contract, and a
        // default would pick one for a caller who did not choose.
        var tool = new Option<string>("--tool") { Required = true, Description = "Registered tool to run (see: wip security tools)" };
        var target = new Option<string>("--target")
        {
            Required = true,
            Description = "What to scan, reachable only inside the declared network (an alias or an address)",
        };
        var timeout = new Option<int>("--timeout")
        {
            // Read from the engine rather than repeated here, so help cannot drift from the
            // deadline a scan would actually get.
            DefaultValueFactory = _ => (int)ScanEngine.DefaultScanTimeout.TotalSeconds,
            Description = "Scan deadline in seconds",
        };
        var output = new Option<string?>("--output")
        {
            Description = "Persist the result, raw report and coverage below this directory",
        };
        var commit = new Option<string?>("--commit")
        {
            Description = "Application revision metadata for the result (not inferred from the sandbox)",
        };
        // ZAP bounds. Defaults are read from the profile so help cannot drift from the plan, and
        // ceilings are stated because ZapProfile.Validate refuses anything above them. Help
        // renders the default itself.
        static Option<int> ZapBound(string name, string what, int defaultValue, int max) => new(name)
        {
            DefaultValueFactory = _ => defaultValue,
            Description = $"ZAP only: {what} (allowed: 1-{max})",
        };
        var spiderMinutes = ZapBound(ZapProfile.SpiderMinutesOption, "spider duration in minutes",
            ZapProfile.DefaultSpiderMinutes, ZapProfile.MaxSpiderMinutes);
        var spiderDepth = ZapBound(ZapProfile.SpiderDepthOption, "spider depth",
            ZapProfile.DefaultSpiderDepth, ZapProfile.MaxSpiderDepth);
        var spiderChildren = ZapBound(ZapProfile.SpiderChildrenOption, "spider children per node",
            ZapProfile.DefaultSpiderChildren, ZapProfile.MaxSpiderChildren);
        var passiveWait = ZapBound(ZapProfile.PassiveWaitMinutesOption, "passive-scan wait in minutes",
            ZapProfile.DefaultPassiveWaitMinutes, ZapProfile.MaxPassiveWaitMinutes);
        var activeScan = new Option<bool>(ZapProfile.ActiveScanOption)
        {
            Description = "ZAP only: also run a bounded active scan, which sends attack requests designed to provoke faults; " +
                          "use only against a target you own",
        };
        var activeMinutes = ZapBound(ZapProfile.ActiveScanMinutesOption, $"active-scan duration in minutes, with {ZapProfile.ActiveScanOption}",
            ZapProfile.DefaultActiveScanMinutes, ZapProfile.MaxActiveScanMinutes);
        // ZAP form login. The values reach the plan inside the scanner sandbox, the scanner
        // process's argv and --debug output, so they are for test accounts of a sandboxed target only.
        const string loginRule = $"a login needs {ZapLogin.LoginUrlOption}, {ZapLogin.LoginBodyOption}, " +
            $"{ZapLogin.UsernameOption} and {ZapLogin.LoggedInRegexOption} or {ZapLogin.LoggedOutRegexOption}; " +
            $"{ZapLogin.PasswordOption} is optional; test accounts only";
        static Option<string?> ZapLoginOption(string name, string what) => new(name)
        {
            Description = $"ZAP only: {what} ({loginRule})",
        };
        var login = new ZapLoginOptions(
            ZapLoginOption(ZapLogin.LoginUrlOption, "URL the login form is POSTed to, inside the --target scope"),
            ZapLoginOption(ZapLogin.LoginBodyOption, "form-urlencoded login body; {%username%} and {%password%} are replaced"),
            ZapLoginOption(ZapLogin.UsernameOption, "login username"),
            ZapLoginOption(ZapLogin.PasswordOption, "login password (may be empty)"),
            ZapLoginOption(ZapLogin.LoggedInRegexOption, "regex a logged-in response matches"),
            ZapLoginOption(ZapLogin.LoggedOutRegexOption, "regex a logged-out response matches"));
        var scan = new Command("scan", "Prepare and run one tool against one target inside the sandbox")
        {
            sandboxName,
            tool,
            target,
            timeout,
            output,
            commit,
            spiderMinutes,
            spiderDepth,
            spiderChildren,
            passiveWait,
            activeScan,
            activeMinutes,
        };
        foreach (var option in login.All) scan.Options.Add(option);
        scan.SetAction(parsed => context(parsed).SecurityScan(
            parsed.GetValue(sandboxName)!, parsed.GetValue(tool)!, parsed.GetValue(target)!, parsed.GetValue(timeout),
            parsed.GetValue(output), parsed.GetValue(commit),
            ZapProfileFrom(parsed, spiderMinutes, spiderDepth, spiderChildren, passiveWait, activeScan, activeMinutes, login,
                parsed.GetValue(tool))));
        security.Subcommands.Add(scan);
        return security;
    }

    /// <summary>
    /// The caller's ZAP bounds, or null when none was given, so the plan stays the default one
    /// and the options stay off for other tools. An active-scan duration without the active
    /// scan is refused: silently dropping it would leave a caller believing an attack ran.
    /// With <paramref name="tool"/>, any <c>--zap-*</c> option for another tool is refused
    /// first, so that error is not hidden behind a ZAP-specific one.
    /// </summary>
    internal static ZapProfile? ZapProfileFrom(ParseResult parsed, Option<int> spiderMinutes, Option<int> spiderDepth,
        Option<int> spiderChildren, Option<int> passiveWait, Option<bool> activeScan, Option<int> activeMinutes,
        ZapLoginOptions? loginOptions = null, string? tool = null)
    {
        static bool Given(ParseResult parsed, Option option) => parsed.GetResult(option) is { Implicit: false };
        if (tool is not null && ScanEngine.Select(tool) is not ZapScanner &&
            new Option[] { spiderMinutes, spiderDepth, spiderChildren, passiveWait, activeScan, activeMinutes }
                .Concat(loginOptions?.All ?? []).Any(option => Given(parsed, option)))
            throw CliContext.ZapOptionsForAnotherTool(tool);
        var active = parsed.GetValue(activeScan);
        var login = loginOptions is null ? null : ZapLoginFrom(parsed, loginOptions);
        if (login is null && !active && !Given(parsed, activeMinutes) &&
            !new Option[] { spiderMinutes, spiderDepth, spiderChildren, passiveWait }.Any(option => Given(parsed, option)))
            return null;
        if (!active && Given(parsed, activeMinutes))
            throw new ConfigException($"{ZapProfile.ActiveScanMinutesOption} requires {ZapProfile.ActiveScanOption}");
        return new ZapProfile(parsed.GetValue(spiderMinutes), parsed.GetValue(spiderDepth), parsed.GetValue(spiderChildren),
            parsed.GetValue(passiveWait), active, parsed.GetValue(activeMinutes), login);
    }

    /// <summary>The <c>--zap-login-*</c> and indicator options of <c>security scan</c>.</summary>
    internal sealed record ZapLoginOptions(Option<string?> LoginUrl, Option<string?> LoginBody, Option<string?> Username,
        Option<string?> Password, Option<string?> LoggedInRegex, Option<string?> LoggedOutRegex)
    {
        internal Option<string?>[] All => [LoginUrl, LoginBody, Username, Password, LoggedInRegex, LoggedOutRegex];
    }

    /// <summary>
    /// The caller's form login, or null when no login option was given. All or nothing: a
    /// partial login is refused naming the missing flag, because a scan that silently ran
    /// unauthenticated would be read as covering the pages behind the login.
    /// </summary>
    internal static ZapLogin? ZapLoginFrom(ParseResult parsed, ZapLoginOptions options)
    {
        if (!options.All.Any(option => parsed.GetResult(option) is { Implicit: false })) return null;
        string Required(Option<string?> option) => parsed.GetValue(option) ??
            throw new ConfigException($"{option.Name} is required when any ZAP login option is given");
        var url = Required(options.LoginUrl);
        var body = Required(options.LoginBody);
        var username = Required(options.Username);
        var loggedIn = parsed.GetValue(options.LoggedInRegex);
        var loggedOut = parsed.GetValue(options.LoggedOutRegex);
        if (loggedIn is null && loggedOut is null)
            throw new ConfigException(
                $"{ZapLogin.LoggedInRegexOption} or {ZapLogin.LoggedOutRegexOption} is required when any ZAP login option is given");
        var login = new ZapLogin(url, body, username, parsed.GetValue(options.Password) ?? "", loggedIn, loggedOut);
        login.Validate();
        return login;
    }

    private static IEnumerable<Command> BuildCommands(Func<ParseResult, CliContext> context)
    {
        var sandbox = new Command("sandbox", "Manage named, ownership-checked sandboxes");
        // The operations share their plumbing, not their meaning, so the loop carries a line
        // for each one rather than one description for all of them.
        foreach (var (operation, summary) in new[]
        {
            ("create", "Create the named sandbox and its declared volumes, or resume it if it exists"),
            ("status", "Print the named sandbox's state, container and owning declaration"),
            ("stop", "Stop the named sandbox, keeping it and its volumes for a later create"),
            ("destroy", "Remove the named sandbox and its container, plus the used ephemeral volumes and declared network nothing else references, keeping persistent volumes"),
            ("exec", "Run a command inside the named sandbox"),
            ("attach", "Attach this terminal to the named sandbox's running container"),
        })
        {
            var name = new Argument<string>("name") { Description = "Sandbox declared in wip.yml" };
            var command = new Command(operation, summary) { name };
            if (operation == "exec")
            {
                var argv = new Argument<string[]>("argv")
                {
                    Arity = ArgumentArity.OneOrMore,
                    Description = "Command and its arguments to run inside the sandbox",
                };
                var timeout = new Option<int>("--timeout") { DefaultValueFactory = _ => 300, Description = "Execution deadline in seconds" };
                // One flag with four spellings, including the bundled -it people type out of
                // docker habit. The two halves it bundles are not a choice the caller has to
                // make: stdin is always attached, and a terminal is requested exactly when
                // wip has one to give, so there is no combination left to select.
                var interactive = new Option<bool>("--interactive", "-i", "-t", "-it")
                {
                    Description =
                        "Keep stdin attached and give the child wip's console, with no deadline " +
                        "(for a shell, REPL, debugger or other interactive CLI)",
                };
                command.Arguments.Add(argv);
                command.Options.Add(timeout);
                command.Options.Add(interactive);
                command.SetAction(parsed =>
                {
                    var wantsInteractive = parsed.GetValue(interactive);

                    // --timeout is reported rather than ignored: silently dropping it would
                    // leave a caller believing an interactive session is bounded when the
                    // whole point of the mode is that it is not.
                    if (wantsInteractive && parsed.GetResult(timeout) is { Implicit: false })
                    {
                        throw new ConfigException(
                            "sandbox exec --interactive has no deadline; drop --timeout, " +
                            "or drop --interactive to run with one");
                    }

                    return context(parsed).Sandbox(
                        "exec", parsed.GetValue(name)!, parsed.GetValue(argv)!, parsed.GetValue(timeout), wantsInteractive);
                });
            }
            else
            {
                var action = operation;
                command.SetAction(parsed => context(parsed).Sandbox(action, parsed.GetValue(name)!, [], 300));
            }
            sandbox.Subcommands.Add(command);
        }
        // A separate verb rather than making status's name optional: a status call that
        // forgot its name would otherwise silently become a full listing, and the name
        // stays required where it is the whole point of the command.
        var list = new Command("list", "Print the status of every sandbox declared in wip.yml");
        list.SetAction(parsed => context(parsed).SandboxList());
        sandbox.Subcommands.Add(list);
        var relayName = new Argument<string>("name") { Description = "Sandbox declared in wip.yml" };
        var relayUpstream = new Option<string?>("--upstream")
        {
            Description = "Herdr's socket path, or pipe name on Windows (default: HERDR_SOCKET_PATH)",
        };
        var relay = new Command("relay", "Relay a sandbox's agent reports to Herdr (host only; pane.report_agent and pane.report_agent_session only)")
        {
            relayName,
            relayUpstream,
        };
        relay.SetAction(parsed => context(parsed).SandboxRelay(parsed.GetValue(relayName)!, parsed.GetValue(relayUpstream)));
        sandbox.Subcommands.Add(relay);
        yield return sandbox;
        yield return Security(context);
        var volume = new Command("volume", "Manage declared storage and reconcile ephemeral use cycles");
        foreach (var (operation, summary) in new[]
        {
            ("create", "Create the named volume if it does not exist yet"),
            ("status", "Print the named volume's state and the declaration that owns it"),
            ("destroy", "Remove the named volume and the data it holds"),
            ("reconcile", "Remove the named ephemeral volume after use if unreferenced, keeping persistent or still referenced volumes"),
            ("sync", "Mirror the host directory the named volume declares in volumes[].sync into it"),
        })
        {
            var name = new Argument<string>("name") { Description = "Volume declared in wip.yml" };
            var command = new Command(operation, summary) { name };
            var action = operation;
            command.SetAction(parsed => context(parsed).Volume(action, parsed.GetValue(name)!));
            volume.Subcommands.Add(command);
        }
        yield return volume;
        yield return Simple("version", "Show wip and WSLC versions", context, ctx => ctx.Version());

        var force = new Option<bool>("--force") { Description = "Overwrite an existing wip.yml" };
        var template = new Option<string?>("--template")
        {
            Description = $"sync.exclude preset: {string.Join(", ", Initializer.TemplateLabels.Keys)} (default: none)",
        };
        var ai = new Option<bool>("--ai")
        {
            Description = "Generate or update wip.yml from a natural-language request using an AI server " +
                "(loopback only unless --allow-remote-ai is given)",
        };
        var url = AiUrlOption();
        var allowRemoteAi = AllowRemoteAiOption();
        var aiProvider = AiProviderOption();
        var init = new Command("init", "Create a starter wip.yml (detects an existing compose file)")
        {
            force,
            template,
            ai,
            aiProvider,
            url,
            allowRemoteAi,
        };
        init.SetAction(parsed => context(parsed).Init(
            parsed.GetValue(force), parsed.GetValue(template), parsed.GetValue(ai), parsed.GetValue(url),
            parsed.GetValue(allowRemoteAi), parsed.GetValue(aiProvider)));
        yield return init;

        yield return DoctorCommand(context);
        yield return HelpCommand(context);
        yield return Simple(
            "manual", "Download the wip wiki so `wip help --ai` can answer offline",
            context, ctx => ctx.ManualDownload());
        yield return Simple("config", "Print the effective configuration", context, ctx => ctx.ShowConfig());

        yield return BuildCommand(context);
        yield return UpCommand(context);
        yield return SyncCommand(context);

        yield return Simple("ps", "Show the current state of the configured container or stack",
            context, ctx => ctx.Ps());
        yield return Simple("status", "Alias for `wip ps`", context, ctx => ctx.Ps());

        yield return Simple("stop", "Stop the configured container and its dependencies without removing them",
            context, ctx => ctx.Stop());
        yield return DownCommand(context);
        yield return Simple("restart", "Restart the configured container or stack (stop, then start — no rebuild)",
            context, ctx => ctx.Restart());

        yield return ExecCommand(context);
        yield return RunCommand(context);
        yield return Simple("shell", "Open a shell in the configured container", context, ctx => ctx.Shell());
        yield return LogsCommand(context);
        yield return DispatchCommand(context);
    }

    private static Option<string?> AiUrlOption() => new("--url")
    {
        Description = "AI server base URL for --ai; non-loopback hosts need --allow-remote-ai " +
            $"(default: {LocalAiProvider.BaseUrlEnvironmentVariable} or {LocalAiProvider.DefaultBaseUrl})",
    };

    private static Option<bool> AllowRemoteAiOption() => new("--allow-remote-ai")
    {
        Description = "Explicitly allow sending data to a non-loopback AI server (including insecure HTTP), " +
            "or to the cloud service behind --ai-provider claude|codex (required on every such run)",
    };

    private static Option<string?> AiProviderOption() => new(AiProviderSelection.OptionName)
    {
        Description = $"AI provider: {string.Join(", ", AiProviderSelection.ValueNames)} " +
            $"(default: {AiProviderSelection.EnvironmentVariable} or openai-compatible); " +
            "claude and codex run that vendor's CLI with your existing sign-in and need --allow-remote-ai",
    };

    private static Command DoctorCommand(Func<ParseResult, CliContext> context)
    {
        var url = AiUrlOption();
        var aiProvider = new Option<string?>(AiProviderSelection.OptionName)
        {
            Description = $"AI provider to check: {string.Join(", ", AiProviderSelection.ValueNames)} " +
                $"(default: {AiProviderSelection.EnvironmentVariable} or openai-compatible; --url alone checks openai-compatible). " +
                "For claude and codex only the executable and administrator-managed configuration are checked",
        };
        var command = new Command("doctor", "Diagnose the development environment") { url, aiProvider };
        command.SetAction(parsed => context(parsed).Doctor(parsed.GetValue(url), parsed.GetValue(aiProvider)));
        return command;
    }

    private static Command HelpCommand(Func<ParseResult, CliContext> context)
    {
        var ai = new Option<bool>("--ai")
        {
            Description = "Ask an AI server how to use wip instead of printing --help " +
                "(loopback only unless --allow-remote-ai is given)",
        };
        var url = AiUrlOption();
        var allowRemoteAi = AllowRemoteAiOption();
        var aiProvider = AiProviderOption();
        var noCache = new Option<bool>("--no-cache")
        {
            Description = "Skip the `wip manual` cache and fetch the wiki manual live for this question",
        };
        var question = new Argument<string[]>("question")
        {
            Arity = ArgumentArity.ZeroOrMore,
            Description = "Question to ask the AI server (requires --ai)",
        };
        var command = new Command("help", "Show usage help (add --ai to ask an AI server instead)")
        {
            ai, aiProvider, url, allowRemoteAi, noCache, question,
        };

        command.SetAction(parsed =>
        {
            if (!parsed.GetValue(ai))
            {
                if (parsed.GetValue(url) is not null)
                {
                    throw new WipException("--url requires --ai");
                }
                if (parsed.GetValue(allowRemoteAi))
                {
                    throw new WipException("--allow-remote-ai requires --ai");
                }

                if (parsed.GetValue(aiProvider) is not null)
                {
                    throw new WipException($"{AiProviderSelection.OptionName} requires --ai");
                }

                if (parsed.GetValue(noCache))
                {
                    throw new WipException("--no-cache requires --ai");
                }

                if ((parsed.GetValue(question) ?? []).Length > 0)
                {
                    throw new WipException("a question requires --ai");
                }

                return ShowHelp();
            }

            return context(parsed).HelpAi(
                parsed.GetValue(url), parsed.GetValue(question) ?? [],
                parsed.GetValue(allowRemoteAi), parsed.GetValue(noCache), parsed.GetValue(aiProvider));
        });

        return command;
    }

    /// <summary>Prints the same text as <c>wip --help</c>, so <c>wip help</c> needs no text of
    /// its own to keep in sync with the real command tree.</summary>
    private static int ShowHelp()
    {
        var invocation = new InvocationConfiguration { EnableDefaultExceptionHandler = false };
        return BuildRoot().Parse(["--help"]).Invoke(invocation);
    }

    /// <summary>The same output as <see cref="ShowHelp"/>, captured as text instead of printed,
    /// so <c>wip help --ai</c> can hand it to the local AI server as grounding context.</summary>
    internal static string HelpText()
    {
        var writer = new StringWriter();
        var invocation = new InvocationConfiguration { EnableDefaultExceptionHandler = false, Output = writer };
        BuildRoot().Parse(["--help"]).Invoke(invocation);
        return writer.ToString();
    }

    private static Command Simple(
        string name,
        string description,
        Func<ParseResult, CliContext> context,
        Func<CliContext, int> action)
    {
        var command = new Command(name, description);
        command.SetAction(parsed => action(context(parsed)));
        return command;
    }

    private static Command BuildCommand(Func<ParseResult, CliContext> context)
    {
        var noCache = new Option<bool>("--no-cache") { Description = "Build without using cached layers" };
        var extra = new Argument<string[]>("extra")
        {
            Arity = ArgumentArity.ZeroOrMore,
            Description = "Extra arguments passed through to the underlying build",
        };
        var command = new Command("build", "Build the configured image") { noCache, extra };
        command.SetAction(parsed =>
            context(parsed).Build(parsed.GetValue(extra) ?? [], parsed.GetValue(noCache)));
        return command;
    }

    private static Command UpCommand(Func<ParseResult, CliContext> context)
    {
        var detach = new Option<bool>("--detach", "-d")
        {
            Description =
                "Return once the containers are running instead of staying attached to the " +
                "primary one (implied by --watch)",
        };
        var sync = new Option<bool>("--sync")
        {
            Description = "Mirror the source into the sync volume first (--no-sync skips)",
            DefaultValueFactory = _ => true,
        };
        var noSync = new Option<bool>("--no-sync") { Description = "Skip the pre-boot mirror" };
        var noCache = new Option<bool>("--no-cache")
        {
            Description = "Build compose-native images without cached layers",
        };
        var watch = new Option<bool>("--watch", "-w")
        {
            Description = "Poll dependencies and restart any exited one whose restart: allows it (implies -d)",
        };
        var interval = new Option<double>("--interval")
        {
            Description = "Seconds between --watch polls",
            DefaultValueFactory = _ => 5,
        };

        var command = new Command(
            "up",
            "Start the configured container and its dependencies, creating them if necessary")
        {
            detach, sync, noSync, noCache, watch, interval,
        };

        command.SetAction(parsed => context(parsed).Up(
            parsed.GetValue(detach),
            parsed.GetValue(sync) && !parsed.GetValue(noSync),
            parsed.GetValue(noCache),
            parsed.GetValue(watch),
            parsed.GetValue(interval)));

        return command;
    }

    private static Command SyncCommand(Func<ParseResult, CliContext> context)
    {
        var watch = new Option<bool>("--watch", "-w") { Description = "Keep re-syncing until interrupted" };
        var interval = new Option<double?>("--interval")
        {
            Description = "Seconds between syncs when watching (default: sync.interval)",
        };

        var command = new Command("sync", "Mirror the source tree into the sync volume") { watch, interval };
        command.SetAction(parsed => context(parsed).Sync(parsed.GetValue(watch), parsed.GetValue(interval)));
        return command;
    }

    private static Command DownCommand(Func<ParseResult, CliContext> context)
    {
        var terminateSession = new Option<bool>("--terminate-session")
        {
            Description =
                "Also run `wslc system session terminate` after removing containers — resets " +
                "the whole WSLC session (every project sharing it, not just this one), which " +
                "is otherwise a manual recovery step for a session-wide mounted-volume limit",
        };

        var command = new Command("down", "Stop and remove the configured container and its dependencies")
        {
            terminateSession,
        };
        command.SetAction(parsed => context(parsed).Down(parsed.GetValue(terminateSession)));
        return command;
    }

    private static Command ExecCommand(Func<ParseResult, CliContext> context)
    {
        var (interactive, noInteractive) = InteractiveOptions();
        var arguments = new Argument<string[]>("command")
        {
            Arity = ArgumentArity.ZeroOrMore,
            Description = "Command and its arguments to run in the running container",
        };
        var command = new Command("exec", "Execute a command in the running container")
        {
            interactive, noInteractive, arguments,
        };

        command.SetAction(parsed => context(parsed).Exec(
            parsed.GetValue(arguments) ?? [],
            parsed.GetValue(interactive) && !parsed.GetValue(noInteractive)));

        return command;
    }

    private static Command RunCommand(Func<ParseResult, CliContext> context)
    {
        var (interactive, noInteractive) = InteractiveOptions();
        var arguments = new Argument<string[]>("command")
        {
            Arity = ArgumentArity.ZeroOrMore,
            Description = "Command and its arguments to run in the new container (default: the image's own)",
        };
        var command = new Command("run", "Run a command in a new container")
        {
            interactive, noInteractive, arguments,
        };

        command.SetAction(parsed => context(parsed).Run(
            parsed.GetValue(arguments) ?? [],
            parsed.GetValue(interactive) && !parsed.GetValue(noInteractive)));

        return command;
    }

    private static Command LogsCommand(Func<ParseResult, CliContext> context)
    {
        var follow = new Option<bool>("--follow", "-f")
        {
            Description = "Keep streaming new log lines as they arrive",
            DefaultValueFactory = _ => true,
        };
        var noFollow = new Option<bool>("--no-follow") { Description = "Print current logs and exit" };
        var services = new Argument<string[]>("services")
        {
            Arity = ArgumentArity.ZeroOrMore,
            Description = "Compose services to read logs from (default: the configured container)",
        };

        var command = new Command("logs", "Follow logs from the configured container or compose services")
        {
            follow, noFollow, services,
        };

        command.SetAction(parsed => context(parsed).Logs(
            parsed.GetValue(services) ?? [],
            parsed.GetValue(follow) && !parsed.GetValue(noFollow)));

        return command;
    }

    private static Command DispatchCommand(Func<ParseResult, CliContext> context)
    {
        var name = new Argument<string?>("name")
        {
            Arity = ArgumentArity.ZeroOrOne,
            Description = "Command defined under commands: in wip.yml",
        };
        var arguments = new Argument<string[]>("args")
        {
            Arity = ArgumentArity.ZeroOrMore,
            Description = "Extra arguments appended to the dispatched command",
        };
        var command = new Command("dispatch", "Run a command defined in wip.yml") { name, arguments };

        command.SetAction(parsed =>
        {
            var target = parsed.GetValue(name);
            if (target is null)
            {
                Console.WriteLine(parsed.CommandResult.Command.Description);
                return 0;
            }

            return context(parsed).Dispatch(target, parsed.GetValue(arguments) ?? []);
        });

        return command;
    }

    /// <summary>
    /// Interactivity defaults on and is switched off by an explicit --no-interactive, which
    /// is how the Ruby CLI's boolean option behaved.
    /// </summary>
    private static (Option<bool> Interactive, Option<bool> NoInteractive) InteractiveOptions() =>
        (new Option<bool>("--interactive")
            {
                Description =
                    "Attach wip's terminal to the command when wip has one, so a shell or REPL " +
                    "works",
                DefaultValueFactory = _ => true,
            },
            new Option<bool>("--no-interactive")
            {
                Description = "Run with no terminal attached, for scripts and CI",
            });
}
