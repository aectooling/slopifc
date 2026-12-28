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
    internal GeometryIteratorHandle(nint pointer, ModelHandle parser) : base(true)
    {
        parserLease = new(parser);
        SetHandle(pointer);
    }
    protected override bool ReleaseHandle()
    {
        Native.GeometryIteratorClose(handle);
        parserLease.Dispose();
        return true;
    }
}

/// <summary>Single-pass, synchronous batch preparation. Dispose even on exhaustion or early exit.
/// Unless Workers is one, threads prepare a bounded distance ahead between pulls.
/// Each pull returns owned arrays with batch-local indices and origin. Retains parser storage after model disposal.</summary>
public sealed class IfcGeometryBatches : IDisposable, IEnumerable<GeometrySnapshot>
{
    private readonly GeometryIteratorHandle handle;
    // Pulls and reports of one iterator take turns. Reads of the model do not wait for them.
    private readonly object gate = new();
    private readonly CancellationToken cancellationToken;
    private readonly GeometryOptions options;
    private readonly CancellationTokenRegistration registration;
    internal GeometryProvenance Provenance { get; set; }
    private bool exhausted;
    private volatile bool disposed;
    internal IfcGeometryBatches(GeometryIteratorHandle handle, CancellationToken cancellationToken, GeometryOptions options)
    {
        this.handle = handle;
        this.options = options;
        this.cancellationToken = cancellationToken;
        registration = cancellationToken.Register(Cancel);
    }
    /// <summary>Does not wait for a running <see cref="Next"/>, which returns its batch and then frees the iterator.</summary>
    public void Dispose()
    {
        disposed = true;
        registration.Dispose();
        handle.Dispose();
    }
    private HandleLease Lease()
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        return new(handle);
    }
    /// <summary>Cooperative request, safe from another thread; a closed iterator ignores cancellation.</summary>
    public void Cancel()
    {
        if (disposed) return;
        try
        {
            using var lease = new HandleLease(handle);
            Native.GeometryIteratorCancel(lease.Pointer);
        }
        catch (ObjectDisposedException) { }
    }
    /// <summary>Returns null on exhaustion. Native failures are terminal; earlier snapshots remain valid.</summary>
    public GeometrySnapshot? Next()
    {
        lock (gate)
        {
            using var lease = Lease();
            if (exhausted) return null;
            var status = Native.GeometryIteratorNext(lease.Pointer, out var batch);
            if (status != 0) throw Failure(status, lease.Pointer);
            if (batch == 0) { exhausted = true; return null; }
            try
            {
                return Provenance.Stamp(IfcPreparedGeometry.CopySnapshot(Native.GeometryBatchDescriptor(batch),
                    Native.GeometryBatchOpeningFallbacks(batch), preparationOptions: options));
            }
            catch
            {
                // A failed managed copy cannot be retried without silently skipping this batch.
                Dispose();
                throw;
            }
            finally { Native.GeometryBatchClose(batch); }
        }
    }
    private Exception Failure(uint status, nint iterator)
    {
        var message = Marshal.PtrToStringUTF8(Native.LastError()) ?? "Geometry preparation failed.";
        GeometryDiagnosticReport? report = null;
        try { report = ReadReport(iterator); }
        catch (Exception error) when (error is IfcException or JsonException or OutOfMemoryException)
        { message += "; report unavailable: " + error.Message; }
        return IfcGeometryException.From(status, message, report, cancellationToken);
    }
    private static GeometryDiagnosticReport ReadReport(nint iterator)
    {
        Native.Check(Native.GeometryIteratorReport(iterator, out var report));
        try { return GeometryDiagnosticReport.Read(report); }
        finally { Native.GeometryReportClose(report); }
    }
    /// <summary>Owned cumulative coverage for pulls so far; does not advance preparation.</summary>
    public GeometryDiagnosticReport GetReport()
    {
        lock (gate)
        {
            using var lease = Lease();
            return ReadReport(lease.Pointer);
        }
    }
    /// <summary>Totals over the products walked so far. After the last batch they cover everything
    /// selected, including products left out after that batch.</summary>
    public GeometryProductCounts GetProductCounts()
    {
        lock (gate)
        {
            using var lease = Lease();
            Native.Check(Native.GeometryIteratorProducts(lease.Pointer, out var products));
            return products.Copy(Native.GeometryIteratorOpeningFallbacks(lease.Pointer));
        }
    }
    public GeometryBatchMemoryStats GetMemoryStats()
    {
        lock (gate)
        {
            using var lease = Lease();
            Native.Check(Native.GeometryIteratorMemory(lease.Pointer, out var memory));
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
    internal static partial uint GeometryIteratorCreate(nint model, in NativeGeometryOptionsV2 options,
        in NativeBatchLimits limits, out nint iterator);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_iterator_products")]
    internal static partial uint GeometryIteratorProducts(nint iterator, out NativeProductCounts products);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_iterator_opening_fallbacks")]
    internal static partial ulong GeometryIteratorOpeningFallbacks(nint iterator);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_batch_opening_fallbacks")]
    internal static partial ulong GeometryBatchOpeningFallbacks(nint batch);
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
