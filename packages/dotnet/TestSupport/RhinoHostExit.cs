using System.Collections.Specialized;
using System.Diagnostics.CodeAnalysis;
using System.Runtime.InteropServices;
using Rhino.Runtime.Notifications;

internal sealed class RhinoHostExit
{
    private const int Failure = 1;
    private const int TeardownTimeout = 2;
    private static readonly TimeSpan TeardownLimit = TimeSpan.FromSeconds(15);

    // Use Rhino's session startup language switch for the English labels.
    // The harness does not set the persisted Rhino language preference.
    public static string[] StartupArguments => ["/nosplash", "/notemplate", "/language=1033"];

    private readonly List<Action> teardown = [];
    private bool teardownFrozen;
    public string? Summary { get; set; }

    // Registration closes when teardown starts, so a step cannot change the list it runs from.
    public void OnTeardown(Action step)
    {
        if (teardownFrozen) throw new InvalidOperationException("Teardown steps must be registered before teardown starts.");
        teardown.Add(step);
    }

    public void DisposeRhinoOnExit(IDisposable core)
    {
        OnTeardown(() => NotificationCenter.Notifications.CollectionChanged += DeclineRhinoUpdate);
        OnTeardown(core.Dispose);
        OnTeardown(() => NotificationCenter.Notifications.CollectionChanged -= DeclineRhinoUpdate);
    }

    [DoesNotReturn]
    public static void Run(Action<RhinoHostExit> checks)
    {
        var host = new RhinoHostExit();
        Exception? assertion = null;
        try { checks(host); }
        catch (Exception error) { assertion = error; }

        // Arm before reporting the result. Even a console write can block the host thread.
        var exitCode = assertion is null ? 0 : Failure;
        var exitClaimed = 0;
        var watchdog = new Thread(() =>
        {
            Thread.Sleep(TeardownLimit);
            if (Interlocked.Exchange(ref exitClaimed, 1) != 0) return;

            var timeoutExitCode = Volatile.Read(ref exitCode) == 0 ? TeardownTimeout : Failure;
            TryLogTimeout($"Rhino host teardown timed out after {TeardownLimit.TotalSeconds:G} seconds.");
            Exit(timeoutExitCode);
        }) { IsBackground = true };
        watchdog.Start();

        RunStep(() =>
        {
            if (assertion is not null) Console.Error.WriteLine(assertion);
            else if (host.Summary is { } summary) Console.WriteLine(summary);
            FlushOutput();
        });
        host.teardownFrozen = true;
        foreach (var step in host.teardown.ToArray()) RunStep(step);
        RunStep(FlushOutput);

        // A watchdog that already claimed the exit will stop the whole process.
        if (Interlocked.Exchange(ref exitClaimed, 1) != 0) watchdog.Join();
        Exit(exitCode);

        void RunStep(Action step)
        {
            try { step(); }
            catch (Exception error)
            {
                Volatile.Write(ref exitCode, Failure);
                try { Console.Error.WriteLine($"Rhino host teardown failed in {step.Method.Name}: {error}"); }
                catch (Exception) { /* A broken diagnostic stream must preserve the failure code. */ }
            }
        }
    }

    private static void FlushOutput()
    {
        Console.Out.Flush();
        Console.Error.Flush();
    }

    [DoesNotReturn]
    private static void Exit(int code)
    {
        // The managed-only test lane also runs on Unix.
        if (!OperatingSystem.IsWindows()) ExitUnix(code);

        // Bypass CLR and Rhino exit hooks, even after a clean shutdown.
        // A successful self-termination stops this thread before the call returns.
        var process = GetCurrentProcess();
        while (true)
        {
            TerminateProcess(process, (uint)code);
            Thread.Sleep(1);
        }
    }

    private static void TryLogTimeout(string message)
    {
        // A teardown callback may be holding a console writer lock on a full pipe.
        // The watchdog waits at most one second for these optional diagnostics.
        try
        {
            var logger = new Thread(() =>
            {
                try
                {
                    Console.Error.WriteLine(message);
                    Console.Error.Flush();
                    Console.Out.Flush();
                }
                catch (Exception)
                {
                    // The streams may be closed or unavailable during shutdown.
                }
            }) { IsBackground = true };
            logger.Start();
            logger.Join(TimeSpan.FromSeconds(1));
        }
        catch (Exception)
        {
            // Termination still proceeds if the diagnostic thread cannot run.
        }
    }

    private static void DeclineRhinoUpdate(object? sender, NotifyCollectionChangedEventArgs args)
    {
        if (args.Action != NotifyCollectionChangedAction.Add || args.NewItems is null) return;

        // Rhino's Toolbars plug-in creates this notification in OnShutdown.
        // Check the originating callback because the dialog uses a generic Eto window.
        // If Rhino shows a localized title, leave it open for the watchdog to handle.
        foreach (Notification notification in args.NewItems)
        {
            var callbackType = notification.ButtonClicked?.Method.DeclaringType;
            var origin = callbackType?.DeclaringType ?? callbackType;
            if (notification.Title != "Update Available" || origin?.FullName != "Toolbars.ToolbarsPlugIn") continue;

            var assembly = origin.Assembly.GetName();
            if (assembly.Name != "Toolbars" || assembly.GetPublicKeyToken() is not { } token ||
                Convert.ToHexString(token) != "552281E97C755530") continue;

            // The plug-in calls ShowModal after adding the notification.
            // Remove this specific notification from inside the modal UI loop.
            Eto.Forms.Application.Instance?.AsyncInvoke(() =>
            {
                if (notification.ShowEventId.HasValue && NotificationCenter.Notifications.Remove(notification))
                    Console.WriteLine("Declined Rhino's pending update for this test run.");
            });
        }
    }

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern nint GetCurrentProcess();

    [DllImport("kernel32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool TerminateProcess(nint process, uint exitCode);

    [DllImport("libc", EntryPoint = "_exit")]
    [DoesNotReturn]
    private static extern void ExitUnix(int code);
}
