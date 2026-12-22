using System.Collections;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;

namespace SlopIfc;

/// <summary>Native byte budgets, held by all workers together. Managed copies, input file storage and report snapshots are outside these limits.</summary>
public sealed record GeometryBatchOptions
{
    public ulong TargetBytes { get; init; } = 8 * 1024 * 1024;
    public ulong OutputLimitBytes { get; init; } = 64 * 1024 * 1024;
    public ulong ScratchLimitBytes { get; init; } = 96 * 1024 * 1024;
    public ulong ContextLimitBytes { get; init; } = 160 * 1024 * 1024;
    public ulong CacheLimitBytes { get; init; } = 64 * 1024 * 1024;
    internal NativeBatchLimits ToNative() => new()
    {
        AbiVersion = 2, DescriptorSize = 48,
        TargetBytes = TargetBytes, OutputLimitBytes = OutputLimitBytes,
        ScratchLimitBytes = ScratchLimitBytes, ContextLimitBytes = ContextLimitBytes,
        CacheLimitBytes = CacheLimitBytes,
    };
}

/// <summary>Native requested allocation capacities; excludes managed snapshots and allocator bookkeeping.</summary>
public readonly record struct GeometryBatchMemoryStats(ulong OutputPeakBytes, ulong ScratchBytes,
    ulong ScratchPeakBytes, ulong ContextBytes, ulong ContextPeakBytes, ulong CacheBytes,
    ulong ConsumerPinnedBytes, ulong ConsumerPinnedPeakBytes, ulong ControlBytes);

[StructLayout(LayoutKind.Sequential)]
internal struct NativeBatchLimits
{
    public uint AbiVersion, DescriptorSize;
    public ulong TargetBytes, OutputLimitBytes, ScratchLimitBytes, ContextLimitBytes, CacheLimitBytes;
}
[StructLayout(LayoutKind.Sequential)]
internal struct NativeBatchMemory
{
    public uint AbiVersion, DescriptorSize;
    public ulong OutputPeakBytes, ScratchBytes, ScratchPeakBytes, ContextBytes, ContextPeakBytes, CacheBytes;
    public ulong ConsumerPinnedBytes, ConsumerPinnedPeakBytes, ControlBytes;
    internal GeometryBatchMemoryStats Copy()
    {
        Native.ValidateDescriptor(AbiVersion, DescriptorSize, 0, 80);
        return new(OutputPeakBytes, ScratchBytes, ScratchPeakBytes, ContextBytes, ContextPeakBytes,
            CacheBytes, ConsumerPinnedBytes, ConsumerPinnedPeakBytes, ControlBytes);
    }
}

internal sealed class GeometryIteratorHandle : SafeHandleZeroOrMinusOneIsInvalid
{
    private readonly HandleLease parserLease;
    private readonly object gate;
    internal GeometryIteratorHandle(nint pointer, ModelHandle parser, object gate) : base(true)
    {
        this.gate = gate;
        parserLease = new(parser);
        SetHandle(pointer);
    }
    protected override bool ReleaseHandle()
    {
        lock (gate)
        {
            try { Native.GeometryIteratorClose(handle); }
            finally { parserLease.Dispose(); }
        }
        return true;
    }
}

/// <summary>Single-pass, synchronous batch preparation. Dispose even on exhaustion or early exit.
/// Unless Workers is one, threads prepare a bounded distance ahead between pulls.
/// Each pull returns owned arrays with batch-local indices and origin. Retains parser storage after model disposal.</summary>
public sealed class IfcGeometryBatches : IDisposable, IEnumerable<GeometrySnapshot>
{
    private readonly GeometryIteratorHandle handle;
    private readonly object gate;
    private readonly CancellationToken cancellationToken;
    private readonly GeometryOptions options;
    private readonly CancellationTokenRegistration registration;
    internal GeometryProvenance Provenance { get; set; }
    private bool exhausted;
    private volatile bool disposed;
    internal IfcGeometryBatches(GeometryIteratorHandle handle, object gate, CancellationToken cancellationToken, GeometryOptions options)
    {
        this.handle = handle;
        this.options = options;
        this.gate = gate;
        this.cancellationToken = cancellationToken;
        registration = cancellationToken.Register(Cancel);
    }
    public void Dispose()
    {
        lock (gate)
        {
            disposed = true;
            registration.Dispose();
            handle.Dispose();
        }
    }
    /// <summary>Cooperative request, safe from another thread; a closed iterator ignores cancellation.</summary>
    public void Cancel()
    {
        if (disposed) return;
        try
        {
            using var lease = new HandleLease(handle);
            Native.GeometryIteratorCancel(handle.DangerousGetHandle());
        }
        catch (ObjectDisposedException) { }
    }
    /// <summary>Returns null on exhaustion. Native failures are terminal; earlier snapshots remain valid.</summary>
    public GeometrySnapshot? Next()
    {
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            using var lease = new HandleLease(handle);
            if (exhausted) return null;
            nint batch = 0;
            try
            {
                var status = Native.GeometryIteratorNext(handle.DangerousGetHandle(), out batch);
                if (status != 0) ThrowFailure(status);
                if (batch == 0) { exhausted = true; return null; }
                return Provenance.Stamp(IfcPreparedGeometry.CopySnapshot(Native.GeometryBatchDescriptor(batch)) with { PreparationOptions = options });
            }
            catch
            {
                // A failed managed copy cannot be retried without silently skipping this batch.
                if (batch != 0) Dispose();
                throw;
            }
            finally
            {
                if (batch != 0) Native.GeometryBatchClose(batch);
            }
        }
    }
    private void ThrowFailure(uint status)
    {
        var message = Marshal.PtrToStringUTF8(Native.LastError()) ?? "Geometry preparation failed.";
        GeometryDiagnosticReport? report = null;
        try { report = GetReport(); }
        catch (Exception error) when (error is IfcException or JsonException or OutOfMemoryException)
        { message += "; report unavailable: " + error.Message; }
        if (status == 7)
        {
            var error = new OperationCanceledException(message, cancellationToken);
            error.Data["GeometryReport"] = report;
            throw error;
        }
        throw new IfcGeometryException(message, status, report);
    }
    /// <summary>Owned cumulative coverage for pulls so far; does not advance preparation.</summary>
    public GeometryDiagnosticReport GetReport()
    {
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            using var lease = new HandleLease(handle);
            nint report = 0;
            try
            {
                Native.Check(Native.GeometryIteratorReport(handle.DangerousGetHandle(), out report));
                Native.Check(Native.GeometryReportJson(report, out var bytes, out var length));
                return JsonSerializer.Deserialize<GeometryDiagnosticReport>(
                    Native.Decode(new NativeSpan { Pointer = bytes, Length = length }),
                    new JsonSerializerOptions { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower })
                    ?? throw new IfcException("Native geometry report is missing.");
            }
            finally { if (report != 0) Native.GeometryReportClose(report); }
        }
    }
    /// <summary>Totals over the products walked so far. After the last batch they cover everything
    /// selected, including products left out after that batch.</summary>
    public GeometryProductCounts GetProductCounts()
    {
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            using var lease = new HandleLease(handle);
            Native.Check(Native.GeometryIteratorProducts(handle.DangerousGetHandle(), out var products));
            return products;
        }
    }
    public GeometryBatchMemoryStats GetMemoryStats()
    {
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            using var lease = new HandleLease(handle);
            Native.Check(Native.GeometryIteratorMemory(handle.DangerousGetHandle(), out var memory));
            return memory.Copy();
        }
    }
    public IEnumerator<GeometrySnapshot> GetEnumerator()
    {
        while (Next() is { } batch) yield return batch;
    }
    IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
}

internal static partial class Native
{
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_iterator_create")]
    internal static partial uint GeometryIteratorCreate(ModelHandle model, in NativeGeometryOptions options,
        in NativeBatchLimits limits, out nint iterator);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_iterator_products")]
    internal static partial uint GeometryIteratorProducts(nint iterator, out GeometryProductCounts products);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_iterator_next")]
    internal static partial uint GeometryIteratorNext(nint iterator, out nint batch);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_iterator_cancel")]
    internal static partial void GeometryIteratorCancel(nint iterator);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_iterator_close")]
    internal static partial void GeometryIteratorClose(nint iterator);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_iterator_memory")]
    internal static partial uint GeometryIteratorMemory(nint iterator, out NativeBatchMemory memory);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_iterator_report")]
    internal static partial uint GeometryIteratorReport(nint iterator, out nint report);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_batch_descriptor")]
    internal static partial nint GeometryBatchDescriptor(nint batch);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_batch_close")]
    internal static partial void GeometryBatchClose(nint batch);
}
