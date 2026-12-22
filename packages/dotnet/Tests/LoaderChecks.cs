using System.Diagnostics;
using System.Reflection;
using System.Runtime.Loader;

namespace SlopIfc;

/// <summary>Loads the library as a plug-in host such as Rhino does: from the plug-in's own folder, in a context of
/// its own that knows nothing about native files.</summary>
internal static class LoaderChecks
{
    internal static void PlugInFolder(string fixture)
    {
        var native = Directory.EnumerateFiles(Path.Combine(AppContext.BaseDirectory, "runtimes"), "*slopifc_native*", SearchOption.AllDirectories)
            .Single(file => file.Contains(System.Runtime.InteropServices.RuntimeInformation.RuntimeIdentifier + Path.DirectorySeparatorChar));
        var root = Directory.CreateDirectory(Path.Combine(AppContext.BaseDirectory, $"plug-ins-{Environment.ProcessId}")).FullName;
        try
        {
            // Beside the assembly, as published for one platform, and in the NuGet layout.
            foreach (var (layout, assets) in new[] { ("flat", ""), ("portable", Path.GetDirectoryName(Path.GetRelativePath(AppContext.BaseDirectory, native))!) })
            {
                var folder = Path.Combine(root, layout);
                Directory.CreateDirectory(Path.Combine(folder, assets));
                File.Copy(typeof(IfcModel).Assembly.Location, Path.Combine(folder, "SlopIfc.dll"));
                var library = Path.Combine(folder, assets, Path.GetFileName(native));
                File.Copy(native, library);
                var context = new AssemblyLoadContext(layout);
                var type = context.LoadFromAssemblyPath(Path.Combine(folder, "SlopIfc.dll")).GetType("SlopIfc.IfcModel")!;
                if (type == typeof(IfcModel)) throw new Exception("The plug-in shares the application's assembly.");
                using (var model = (IDisposable)type.GetMethod("Open", [typeof(string)])!.Invoke(null, [fixture])!)
                    if ((ulong)type.GetProperty("Count")!.GetValue(model)! != 19) throw new Exception("The plug-in read a wrong count.");
                using var process = Process.GetCurrentProcess();
                if (!process.Modules.Cast<ProcessModule>().Any(module => string.Equals(module.FileName, library, StringComparison.OrdinalIgnoreCase)))
                    throw new Exception($"The plug-in did not load {library}.");
            }
            // A file that is no library: the error names it.
            var broken = Directory.CreateDirectory(Path.Combine(root, "broken")).FullName;
            File.Copy(typeof(IfcModel).Assembly.Location, Path.Combine(broken, "SlopIfc.dll"));
            var damaged = Path.Combine(broken, Path.GetFileName(native));
            File.WriteAllText(damaged, "not a library");
            var open = new AssemblyLoadContext("broken").LoadFromAssemblyPath(Path.Combine(broken, "SlopIfc.dll")).GetType("SlopIfc.IfcModel")!.GetMethod("Open", [typeof(string)])!;
            try { open.Invoke(null, [fixture]); throw new Exception("A damaged library was loaded."); }
            catch (TargetInvocationException error) when (error.InnerException is DllNotFoundException { Message: var message } && message.Contains(damaged)) { }
        }
        finally
        {
            // Windows keeps a loaded library's file until the process ends. The next run removes it.
            foreach (var old in Directory.EnumerateDirectories(AppContext.BaseDirectory, "plug-ins-*"))
                try { Directory.Delete(old, recursive: true); } catch (UnauthorizedAccessException) { } catch (IOException) { }
        }
    }
}
