using System.Runtime.InteropServices;

namespace SlopIfc;

public enum IfcClashAlignment
{
    /// <summary>Use compatible map coordinates in metres, or local metres if every reader lacks a map operation.</summary>
    Auto,
    /// <summary>Ignore all coordinate operations. The caller asserts the engineering frames coincide.</summary>
    Local,
}

public static partial class IfcClashDetector
{
    /// <summary>Check a federation without merging files. Element ModelId is the reader index.
    /// Geometry settings apply independently to each reader. Set betweenModelsOnly to skip
    /// same-reader pairs before narrow-phase testing.</summary>
    public static unsafe IfcClashReport Detect(IReadOnlyList<IIfcReader> readers, IfcClashOptions? options = null,
        bool betweenModelsOnly = false, IfcClashAlignment alignment = IfcClashAlignment.Auto,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(readers);
        cancellationToken.ThrowIfCancellationRequested();
        if (!Enum.IsDefined(alignment)) throw new ArgumentOutOfRangeException(nameof(alignment));
        var count = readers.Count;
        if (count == 0) throw new ArgumentException("Supply at least one reader.", nameof(readers));
        options ??= new();
        if ((options with { Geometry = null }).HasSelector)
            throw new ArgumentException("Use a common Geometry selector for a federation.", nameof(options));
        var native = options.ToNative();
        var common = options.Geometry ?? new();
        var identifier = common.EncodeIdentifier();
        var quality = common.CurveQuality?.ToNative() ?? default;
        var flags = (alignment == IfcClashAlignment.Local ? 1u : 0) | (betweenModelsOnly ? 2u : 0);
        using var cancellation = new NativeCancellationScope(cancellationToken);
        var leases = new HandleLease?[count];
        var selections = new GCHandle[count];
        var diagnostics = new nint[count];
        nint report = 0;
        try
        {
            fixed (NativeClashReader* inputs = new NativeClashReader[count])
            fixed (NativeGeometryOptionsV2* descriptors = new NativeGeometryOptionsV2[count])
            fixed (byte* name = identifier)
            fixed (nint* outputs = diagnostics)
            {
                for (int i = 0; i < count; ++i)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    var lease = readers[i] switch
                    {
                        IfcModel model => model.Lease(),
                        IfcEditModel live => live.WithProjection(model => model.Lease(), cancellationToken),
                        IfcEditedModel edited => edited.GetGeometryModel(cancellationToken).Lease(),
                        null => throw new ArgumentException($"Reader {i} is null.", nameof(readers)),
                        _ => throw new NotSupportedException($"Unsupported IFC reader at index {i}."),
                    };
                    leases[i] = lease;
                    var ids = IfcModel.ClashSelection(lease.Pointer, common, cancellationToken);
                    if (ids != null) selections[i] = GCHandle.Alloc(ids, GCHandleType.Pinned);
                    var data = ids == null ? null : (ulong*)selections[i].AddrOfPinnedObject();
                    descriptors[i] = common.ToNative(data, ids?.Length, &quality, name, identifier?.Length ?? 0);
                    inputs[i] = new() { File = lease.Pointer, Geometry = &descriptors[i] };
                }
                var status = ClashNative.DetectReaders(inputs, (uint)count, flags, in native, cancellation.Pointer,
                    out report, outputs, out var fallbacks);
                var message = status == 0 ? "" : Marshal.PtrToStringUTF8(Native.LastError()) ?? "Clash detection failed.";
                var reports = diagnostics.Select(p => p == 0 ? null : GeometryDiagnosticReport.Read(p)).ToArray();
                if (status != 0)
                {
                    if (reports.FirstOrDefault(r => r?.Failure != null) is { } failed)
                        throw IfcGeometryException.From(status, message, failed, cancellationToken);
                    if (status == 7) throw new OperationCanceledException(message, cancellationToken);
                    throw new IfcException(message, status);
                }
                return IfcClashReport.Read(report, null, null, fallbacks) with { ReaderReports = reports };
            }
        }
        finally
        {
            if (report != 0) ClashNative.ReportClose(report);
            foreach (var diagnostic in diagnostics) if (diagnostic != 0) Native.GeometryReportClose(diagnostic);
            foreach (var selection in selections) if (selection.IsAllocated) selection.Free();
            foreach (var lease in leases) lease?.Dispose();
        }
    }
}

public sealed partial class IfcModel
{
    internal static ulong[]? ClashSelection(nint file, GeometryOptions options, CancellationToken token) =>
        SelectGeometry(file, options, token)?.ToArray();
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct NativeClashReader
{
    public nint File;
    public NativeGeometryOptionsV2* Geometry;
}

internal static partial class ClashNative
{
    [LibraryImport(Native.Library, EntryPoint = "slopifc_native_clash_detect_readers")]
    internal static unsafe partial uint DetectReaders(NativeClashReader* readers, uint count, uint flags,
        in NativeClashOptions options, nint token, out nint report, nint* reports, out ulong openingFallbacks);
}
