using System.Reflection;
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
    internal static T ReadDescriptor<T>(nint pointer) where T : unmanaged
    {
        if (pointer == 0) throw new IfcException("Native descriptor is missing.");
        ValidateDescriptor((uint)Marshal.ReadInt32(pointer), (uint)Marshal.ReadInt32(pointer, 4),
            0, (uint)Marshal.SizeOf<T>());
        return Marshal.PtrToStructure<T>(pointer);
    }
    internal static unsafe ReadOnlySpan<T> ReadSpan<T>(NativeSpan span) where T : unmanaged
    {
        if (span.Length == 0) return [];
        if (span.Pointer == 0 || span.Length > int.MaxValue) throw new IfcException("Invalid native array span.");
        return new ReadOnlySpan<T>((void*)span.Pointer, checked((int)span.Length));
    }
    internal static T[] Copy<T>(NativeSpan span) where T : unmanaged => ReadSpan<T>(span).ToArray();
    internal static string Decode(NativeSpan span) => System.Text.Encoding.UTF8.GetString(ReadSpan<byte>(span));
    internal static void ValidateDescriptor(uint version, uint size, ulong reserved, uint expected)
    {
        if (version != 1 || size != expected || reserved != 0) throw new IfcException("Incompatible native descriptor.");
    }
    internal const string Library = "slopifc_native";
    private static readonly Lazy<nint> Loaded = new(LoadLibrary);
    static Native() => NativeLibrary.SetDllImportResolver(typeof(Native).Assembly, Resolve);
    /// <summary>Registers the resolver and loads the version-checked library.</summary>
    internal static void EnsureLoaded() => _ = Loaded.Value;
    internal static bool HasExport(string name) => NativeLibrary.TryGetExport(Loaded.Value, name, out _);
    private static nint Resolve(string name, Assembly assembly, DllImportSearchPath? searchPath) => name == Library ? Loaded.Value : 0;
    private static nint LoadLibrary()
    {
        if (IntPtr.Size != 8) throw new PlatformNotSupportedException("SlopIfc requires a 64-bit process.");
        string rid;
        string filename;
        if (OperatingSystem.IsWindows() && RuntimeInformation.ProcessArchitecture == Architecture.X64)
        { rid = "win-x64"; filename = "slopifc_native.dll"; }
        else if (OperatingSystem.IsMacOS() && RuntimeInformation.ProcessArchitecture is Architecture.Arm64 or Architecture.X64)
        { rid = RuntimeInformation.ProcessArchitecture == Architecture.Arm64 ? "osx-arm64" : "osx-x64"; filename = "libslopifc_native.dylib"; }
        else if (OperatingSystem.IsLinux() && RuntimeInformation.ProcessArchitecture is Architecture.Arm64 or Architecture.X64)
        { rid = RuntimeInformation.ProcessArchitecture == Architecture.Arm64 ? "linux-arm64" : "linux-x64"; filename = "libslopifc_native.so"; }
        else throw new PlatformNotSupportedException("SlopIfc supports Windows x64, macOS arm64/x64, and glibc Linux arm64/x64.");
        var assemblyDirectory = Path.GetDirectoryName(typeof(Native).Assembly.Location);
        var directories = new[] { assemblyDirectory, AppContext.BaseDirectory }.Where(p => !string.IsNullOrEmpty(p)).Distinct();
        foreach (var directory in directories)
        foreach (var path in new[] { Path.Combine(directory!, filename), Path.Combine(directory!, "runtimes", rid, "native", filename) })
        {
            if (!File.Exists(path)) continue;
            var library = NativeLibrary.Load(path);
            try
            {
                if (!NativeLibrary.TryGetExport(library, "slopifc_native_abi_version", out var symbol))
                    throw new IfcException("Native library does not provide the SlopIfc public ABI.");
                var version = Marshal.GetDelegateForFunctionPointer<VersionFunction>(symbol)();
                ValidateVersion(version);
                return library;
            }
            catch { NativeLibrary.Free(library); throw; }
        }
        throw new DllNotFoundException($"SlopIfc native asset {rid}/{filename} is missing from the application or assembly directory.");
    }
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate uint VersionFunction();
    internal static void ValidateVersion(uint version)
    {
        if (version != 1) throw new IfcException($"SlopIfc native ABI mismatch: managed binding requires 1, loaded {version}.");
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
    [LibraryImport(Library, EntryPoint = "slopifc_geometry_close")]
    internal static partial void GeometryClose(nint geometry);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_prepare_reported")]
    internal static unsafe partial uint PrepareGeometryReported(ModelHandle file, uint flags, uint mode, ulong capacity, uint selected, ulong* ids, ulong count, CancellationHandle token, out nint geometry, out nint report);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_prepare_quality")]
    internal static unsafe partial uint PrepareGeometryQuality(ModelHandle file, uint flags, uint mode, ulong capacity, uint selected, ulong* ids, ulong count, CancellationHandle token, in NativeCurveQuality quality, out nint geometry, out nint report);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_report_json")]
    internal static partial uint GeometryReportJson(nint report, out nint bytes, out ulong length);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_report_close")]
    internal static partial void GeometryReportClose(nint report);
}

// Keep ownership across both the native call and subsequent reads of borrowed memory.
internal readonly struct HandleLease : IDisposable
{
    private readonly SafeHandle handle;
    internal HandleLease(SafeHandle handle)
    {
        var added = false;
        handle.DangerousAddRef(ref added);
        this.handle = handle;
    }
    public void Dispose() => handle.DangerousRelease();
}
