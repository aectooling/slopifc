using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace SlopIfc;

public class IfcException : Exception
{
    public uint? NativeStatus { get; }
    public IfcException(string message, uint? nativeStatus = null) : base(message) => NativeStatus = nativeStatus;
    protected IfcException(string message, uint status, Exception innerException) : base(message, innerException) =>
        NativeStatus = status;
}

[StructLayout(LayoutKind.Sequential)]
internal struct NativeSpan { public nint Pointer; public ulong Length; }

internal sealed class ModelHandle : SafeHandleZeroOrMinusOneIsInvalid
{
    internal ModelHandle(nint value) : base(true) => SetHandle(value);
    protected override bool ReleaseHandle() { Native.Close(handle); return true; }
}
internal sealed class GeometryHandle : SafeHandleZeroOrMinusOneIsInvalid
{
    internal GeometryHandle(nint value) : base(true) => SetHandle(value);
    protected override bool ReleaseHandle() { Native.GeometryClose(handle); return true; }
}

internal static partial class Native
{
    // Validate the fixed header before reading a version-dependent payload.
    internal static unsafe T ReadDescriptor<T>(nint pointer, uint version) where T : unmanaged
    {
        if (pointer == 0) throw new IfcException("Native descriptor is missing.");
        ValidateDescriptor((uint)Marshal.ReadInt32(pointer), (uint)Marshal.ReadInt32(pointer, 4),
            0, (uint)sizeof(T), version);
        return *(T*)pointer;
    }
    internal static unsafe ReadOnlySpan<T> ReadSpan<T>(NativeSpan span) where T : unmanaged
    {
        if (span.Length == 0) return [];
        if (span.Pointer == 0 || span.Length > int.MaxValue) throw new IfcException("Invalid native array span.");
        return new ReadOnlySpan<T>((void*)span.Pointer, checked((int)span.Length));
    }
    internal static T[] Copy<T>(NativeSpan span) where T : unmanaged => ReadSpan<T>(span).ToArray();
    internal static string Decode(NativeSpan span) => System.Text.Encoding.UTF8.GetString(ReadSpan<byte>(span));
    internal static void ValidateDescriptor(uint version, uint size, ulong reserved, uint expected, uint expectedVersion = 1)
    {
        if (version != expectedVersion || size != expected || reserved != 0) throw new IfcException("Incompatible native descriptor.");
    }
    internal const string Library = "slopifc_native";
    private static readonly Lazy<nint> Loaded = new(LoadLibrary);

    // A static constructor would hide a load failure in a TypeInitializationException.
    [System.Runtime.CompilerServices.ModuleInitializer]
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Usage", "CA2255", Justification = "The resolver must be set before any native call.")]
    internal static void SetResolver() => NativeLibrary.SetDllImportResolver(typeof(Native).Assembly,
        static (name, _, _) => name == Library ? Loaded.Value : 0);

    [System.Diagnostics.CodeAnalysis.UnconditionalSuppressMessage("SingleFile", "IL3000",
        Justification = "Location is empty in a single file. The application directory and the runtime's own search cover that.")]
    private static nint LoadLibrary()
    {
        var system = OperatingSystem.IsWindows() ? "win" : OperatingSystem.IsMacOS() ? "osx" : "linux";
        var rid = $"{system}-{RuntimeInformation.ProcessArchitecture.ToString().ToLowerInvariant()}";
        var file = system switch { "win" => "slopifc_native.dll", "osx" => "libslopifc_native.dylib", _ => "libslopifc_native.so" };
        var assembly = typeof(Native).Assembly;
        var asset = Path.Combine("runtimes", rid, "native", file);
        var paths = new List<string>();
        // Beside the assembly: an application, a plug-in folder, or lib/<framework> in the NuGet cache.
        if (Path.GetDirectoryName(assembly.Location) is { Length: > 0 } directory)
            paths.AddRange([Path.Combine(directory, file), Path.Combine(directory, asset),
                Path.GetFullPath(Path.Combine(directory, "..", "..", asset))]);
        paths.AddRange([Path.Combine(AppContext.BaseDirectory, file), Path.Combine(AppContext.BaseDirectory, asset)]);
        foreach (var path in paths)
            if (File.Exists(path)) return CheckVersion(Load(path, rid), path);
        // The runtime also knows the directory a single file extracts to and the assets in deps.json.
        if (NativeLibrary.TryLoad(Library, assembly, null, out var library)) return CheckVersion(library, null);
        throw new DllNotFoundException($"The SlopIfc native library for {rid} was not found. " +
            "The package has win-x64, osx-arm64, osx-x64, linux-x64 and linux-arm64 (glibc). Tried the runtime's own search and:" +
            string.Concat(paths.Distinct().Select(path => Environment.NewLine + "  " + path)));
    }
    private static nint Load(string path, string rid)
    {
        try { return NativeLibrary.Load(path); }
        catch (Exception error) when (error is BadImageFormatException or DllNotFoundException)
        {
            throw new DllNotFoundException($"{path} is not a SlopIfc native library for {rid}: {error.Message}", error);
        }
    }
    /// <summary>A null path stands for a library that the runtime's own search found.</summary>
    private static unsafe nint CheckVersion(nint library, string? path)
    {
        const uint required = 2;
        var version = NativeLibrary.TryGetExport(library, "slopifc_native_abi_version", out var export)
            ? ((delegate* unmanaged[Cdecl]<uint>)export)() : 0;
        if (version == required) return library;
        // Windows uses the base address as the handle.
        using var process = System.Diagnostics.Process.GetCurrentProcess();
        path ??= process.Modules.Cast<System.Diagnostics.ProcessModule>().FirstOrDefault(module => module.BaseAddress == library)?.FileName
            ?? $"the {Library} that the runtime's own search found";
        NativeLibrary.Free(library);
        throw new IfcException($"SlopIfc needs native ABI {required}, but {path} has {(version == 0 ? "none" : version)}.");
    }
    internal static void Check(uint status, CancellationToken cancellationToken = default)
    {
        if (status == 0) return;
        var message = Marshal.PtrToStringUTF8(LastError()) ?? "Native operation failed.";
        if (status == 7) throw new OperationCanceledException(message, cancellationToken);
        throw new IfcException(message, status);
    }
    internal static unsafe (bool RingsSurvive, bool RoundedCollapse) CheckFacetedRings(
        ReadOnlySpan<double> positions, ReadOnlySpan<uint> ringLengths, bool checkDisplay)
    {
        fixed (double* points = positions)
        fixed (uint* lengths = ringLengths)
        {
            Check(CheckFacetedRings(points, (ulong)positions.Length / 3, lengths, (ulong)ringLengths.Length,
                checkDisplay ? 1u : 0u, out var flags));
            return ((flags & 1) != 0, (flags & 2) != 0);
        }
    }

    [LibraryImport(Library, EntryPoint = "slopifc_native_check_faceted_rings")]
    private static unsafe partial uint CheckFacetedRings(double* positions, ulong pointCount, uint* ringLengths,
        ulong ringCount, uint checkDisplay, out uint flags);

    [LibraryImport(Library, EntryPoint = "slopifc_native_close")]
    internal static partial void Close(nint handle);
    [LibraryImport(Library, EntryPoint = "slopifc_native_last_error")]
    internal static partial nint LastError();
    [LibraryImport(Library, EntryPoint = "slopifc_geometry_descriptor")]
    internal static partial nint GeometryDescriptor(GeometryHandle geometry);
    [LibraryImport(Library, EntryPoint = "slopifc_geometry_opening_fallbacks")]
    internal static partial ulong GeometryOpeningFallbacks(GeometryHandle geometry);
    [LibraryImport(Library, EntryPoint = "slopifc_geometry_close")]
    internal static partial void GeometryClose(nint geometry);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_prepare")]
    internal static partial uint PrepareGeometry(nint file, in NativeGeometryOptionsV2 options, nint token, out nint geometry, out nint report);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_report_json")]
    internal static partial uint GeometryReportJson(nint report, out nint bytes, out ulong length);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_report_close")]
    internal static partial void GeometryReportClose(nint report);
}

// Keep ownership across both the native call and subsequent reads of borrowed memory.
internal readonly struct HandleLease : IDisposable
{
    private readonly SafeHandle handle;
    /// <summary>For native calls: marshalling the handle itself would count every call a second time.</summary>
    internal nint Pointer => handle.DangerousGetHandle();
    internal HandleLease(SafeHandle handle)
    {
        var added = false;
        handle.DangerousAddRef(ref added);
        this.handle = handle;
    }
    public void Dispose() => handle.DangerousRelease();
}
