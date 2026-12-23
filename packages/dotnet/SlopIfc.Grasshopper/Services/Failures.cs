using System.Diagnostics;

namespace SlopIfc.Grasshopper.Services;

internal static class Failures
{
    /// <summary>What a component shows for a failure: its message and type, then every inner cause.
    /// Advice the plug-in raises on purpose reads as written.</summary>
    internal static string Describe(Exception failure)
    {
        var advice = failure.InnerException is null && (failure.GetType() == typeof(ArgumentException) || failure.GetType() == typeof(InvalidOperationException)) &&
            failure.TargetSite?.Module == typeof(Failures).Module;
        if (advice) return failure.Message;
        var text = $"{failure.Message} [{failure.GetType().Name}]";
        for (var cause = failure.InnerException; cause is not null; cause = cause.InnerException) text += $"\nCause: {cause.Message} [{cause.GetType().Name}]";
        return text;
    }

    /// <summary>Runs every step of a release, also after one that fails, so nothing waits for it for ever.</summary>
    internal static void RunAll(params Action[] steps)
    {
        foreach (var step in steps)
            try { step(); }
            catch (Exception failure) { Trace.TraceError("SlopIfc could not release a part of a model: " + Describe(failure)); }
    }
}

/// <summary>What tells that a file changed without reading it. Look it up off the UI thread.</summary>
internal sealed record FileStamp(long Length, DateTime LastWrite)
{
    /// <summary>Null for a file that does not exist.</summary>
    internal static FileStamp? Of(string path) => new FileInfo(path) is { Exists: true } file ? new(file.Length, file.LastWriteTimeUtc) : null;
}
