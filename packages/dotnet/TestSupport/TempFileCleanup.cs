using System.Diagnostics;

internal static class TempFileCleanup
{
    private static readonly TimeSpan RetryWindow = TimeSpan.FromSeconds(2);
    private static readonly TimeSpan RetryInterval = TimeSpan.FromMilliseconds(50);

    public static void Delete(string path)
    {
        var elapsed = Stopwatch.StartNew();
        while (true)
        {
            try
            {
                File.Delete(path);
                return;
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                // Windows scanners and winding-down workers can briefly deny deletion.
                var remaining = RetryWindow - elapsed.Elapsed;
                if (OperatingSystem.IsWindows() && error is IOException &&
                    (error.HResult & 0xffff) is 32 or 33 && remaining > TimeSpan.Zero)
                {
                    Thread.Sleep(remaining < RetryInterval ? remaining : RetryInterval);
                    continue;
                }

                try { Console.Error.WriteLine($"Warning. Could not delete temporary file '{path}'. {error.Message}"); }
                catch (Exception) { /* A failed cleanup warning must preserve the check result. */ }
                return;
            }
        }
    }
}
