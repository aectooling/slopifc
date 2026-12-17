using System.Reflection;
using System.IO.Compression;
using System.Diagnostics.CodeAnalysis;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

internal static class Program
{
    internal static string PluginDirectory { get; private set; } = AppContext.BaseDirectory;
    internal static string? ExamplePath { get; private set; }
    internal static bool GenerateExamples { get; private set; }
    internal static string? ExamplesDirectory { get; private set; }
    internal static string? ScreenshotsDirectory { get; private set; }
    [STAThread]
    [DoesNotReturn]
    private static void Main(string[] args) => RhinoHostExit.Run(host => Run(args, host));

    private static void Run(string[] args, RhinoHostExit host)
    {
        if (!OperatingSystem.IsWindows())
            throw new PlatformNotSupportedException("The host integration checks require Windows and a licensed Rhino 8 installation.");
        var rhinoSystem = @"C:\Program Files\Rhino 8\System";
        for (var i = 0; i < args.Length; i++)
        {
            if (args[i] == "--rhino" && i + 1 < args.Length) rhinoSystem = Path.GetFullPath(args[++i]);
            else if (args[i] == "--example" && i + 1 < args.Length) ExamplePath = Path.GetFullPath(args[++i]);
            else if (args[i] == "--examples" && i + 1 < args.Length) { ExamplesDirectory = Path.GetFullPath(args[++i]); GenerateExamples = true; }
            else if ((args[i] == "--check-examples" || args[i] == "--examples-check") && i + 1 < args.Length) ExamplesDirectory = Path.GetFullPath(args[++i]);
            else if (args[i] == "--screenshots" && i + 1 < args.Length) ScreenshotsDirectory = Path.GetFullPath(args[++i]);
            else if (args[i] == "--package" && i + 1 < args.Length)
            {
                var extracted = Path.Combine(Path.GetTempPath(), "slopifc-gh-host-" + Guid.NewGuid().ToString("N"));
                Directory.CreateDirectory(extracted);
                ZipFile.ExtractToDirectory(Path.GetFullPath(args[++i]), extracted);
                PluginDirectory = extracted;
                // Windows locks the loaded package assemblies for the lifetime of the host.
                Console.WriteLine($"Extracted package retained at {extracted}; remove it after the test process exits.");
            }
            else throw new ArgumentException("Usage: [--rhino RHINO_SYSTEM_FOLDER] [--package YAK_PATH] [--example GHX_PATH] [--examples OUTPUT_FOLDER] [--check-examples EXISTING_FOLDER] [--screenshots OUTPUT_FOLDER]");
        }
        if (ScreenshotsDirectory is not null && ExamplesDirectory is null)
            throw new ArgumentException("Screenshots require --examples or --check-examples.");
        var grasshopper = Path.GetFullPath(Path.Combine(rhinoSystem, "../Plug-ins/Grasshopper"));
        if (!File.Exists(Path.Combine(rhinoSystem, "RhinoLibrary.dll")))
            throw new FileNotFoundException($"RhinoLibrary.dll was not found in {rhinoSystem}.");
        Environment.SetEnvironmentVariable("PATH", rhinoSystem + Path.PathSeparator + Environment.GetEnvironmentVariable("PATH"));
        SetDllDirectory(rhinoSystem);
        AssemblyLoadContext.Default.Resolving += (_, name) =>
        {
            foreach (var folder in new[] { PluginDirectory, Path.Combine(rhinoSystem, "netcore"), rhinoSystem, grasshopper })
            {
                var extension = name.Name == "SlopIfc.Grasshopper" ? ".gha" : ".dll";
                var path = Path.Combine(folder, name.Name + extension);
                if (File.Exists(path)) return AssemblyLoadContext.Default.LoadFromAssemblyPath(path);
            }
            return null;
        };
        RunWithRhino(host);
    }

    // Resolve the installed Rhino runtime before the JIT encounters Rhino/GH types.
    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void RunWithRhino(RhinoHostExit host) => HostChecks.Run(host);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool SetDllDirectory(string path);
}
