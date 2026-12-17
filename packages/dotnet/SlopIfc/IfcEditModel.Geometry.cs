using System.Security.Cryptography;
using System.Text.Json;

namespace SlopIfc;

public sealed partial class IfcEditModel
{
    private readonly record struct ProjectionStamp(IfcGeometryRevision Geometry, ulong StorageGeneration);

    private sealed class CachedProjection(ProjectionStamp stamp, IfcModel reader)
    {
        private int references = 1; // The cache owns one reference until replacement or disposal.
        internal ProjectionStamp Stamp { get; } = stamp;
        internal IfcModel Reader { get; } = reader;

        internal void Retain() => Interlocked.Increment(ref references);
        internal void Release()
        {
            var interrupt = new CloseInterrupt();
            Release(ref interrupt);
            interrupt.Rethrow();
        }

        internal void Release(ref CloseInterrupt interrupt)
        {
            if (Interlocked.Decrement(ref references) == 0) interrupt.DisposeReader(Reader);
        }
    }

    // Acquired under projectionLock. The operation can use the reader even if
    // a different operation replaces the cache or closes the edit model.
    private readonly struct ProjectionLease : IDisposable
    {
        private readonly CachedProjection projection;

        internal ProjectionLease(CachedProjection projection)
        {
            this.projection = projection;
            projection.Retain();
        }

        internal IfcModel Reader => projection.Reader;
        internal IfcGeometryRevision Revision => projection.Stamp.Geometry;
        public void Dispose() => projection.Release();
    }

    private readonly object projectionLock = new();
    private readonly SemaphoreSlim projectionBuild = new(1, 1);
    private CachedProjection? projection;

    public IfcGeometryRevision GeometryRevision => ReadProjectionStamp().Geometry;

    private ProjectionStamp ReadProjectionStamp()
    {
        var state = EditReads.NativeState(handle);
        return new(new(state.OwnerGeneration, state.Revision), state.StorageGeneration);
    }

    private void ClearProjection()
    {
        var interrupt = new CloseInterrupt();
        ClearProjection(ref interrupt);
        interrupt.Rethrow();
    }

    private void ClearProjection(ref CloseInterrupt interrupt)
    {
        CachedProjection? previous;
        interrupt.Enter(projectionLock);
        try
        {
            previous = projection;
            projection = null;
        }
        finally { Monitor.Exit(projectionLock); }
        previous?.Release(ref interrupt);
    }

    private ProjectionLease GetProjection(CancellationToken token)
    {
        ObjectDisposedException.ThrowIf(handle.IsClosing, this);
        projectionBuild.Wait(token);
        try
        {
            for (var attempt = 0; attempt < 3; attempt++)
            {
                token.ThrowIfCancellationRequested();
                var stamp = ReadProjectionStamp();
                lock (projectionLock)
                {
                    ObjectDisposedException.ThrowIf(handle.IsClosing, this);
                    if (projection is { } cached && cached.Stamp == stamp)
                        return new(cached);
                }
                ClearProjection();

                var reader = OpenProjection(stamp, token);
                if (reader is null) continue;
                try
                {
                    token.ThrowIfCancellationRequested();
                    if (ReadProjectionStamp() != stamp) continue;
                    lock (projectionLock)
                    {
                        ObjectDisposedException.ThrowIf(handle.IsClosing, this);
                        projection = new(stamp, reader);
                        reader = null;
                        return new(projection);
                    }
                }
                finally { reader?.Dispose(); }
            }
            throw new IfcStaleRevisionException("The edit revision changed during all three projection attempts.", null);
        }
        finally { projectionBuild.Release(); }
    }

    // The projection is an eager reader over the committed revision's own bytes, so geometry,
    // analytics and georeferencing see edited and created content. The save pins the revision; a
    // stale save returns null and the caller retries. Revision zero must reproduce the opening bytes.
    private unsafe IfcModel? OpenProjection(ProjectionStamp stamp, CancellationToken token)
    {
        var revision = stamp.Geometry.Revision;
        using var lease = Lease();
        using var cancellation = new EditCancellation(token);
        var options = Options(cancellation, revision);
        var status = EditNative.SaveBuffered(handle, &options, out var result, out var save, out var error);
        using var owned = new EditResult(result);
        try
        {
            if (status == (uint)IfcEditErrorCode.StaleRevision)
            {
                if (error != 0) EditNative.ErrorRelease(error);
                return null;
            }
            EditNative.Check(status, error, token);
            var bytes = Native.ReadSpan<byte>(owned.View().Bytes);
            if (revision == 0 && !SourceDigestMatches(bytes, token))
                throw new IfcException("The unedited revision no longer reproduces its opening bytes.");
            token.ThrowIfCancellationRequested();
            if (ReadProjectionStamp() != stamp) return null;
            return IfcModel.Open(bytes);
        }
        finally { if (save != 0) EditNative.ReleaseSave(save); }
    }

    private bool SourceDigestMatches(ReadOnlySpan<byte> bytes, CancellationToken token)
    {
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        while (!bytes.IsEmpty)
        {
            token.ThrowIfCancellationRequested();
            var length = Math.Min(bytes.Length, 1024 * 1024);
            hash.AppendData(bytes[..length]);
            bytes = bytes[length..];
        }
        return hash.GetHashAndReset().AsSpan().SequenceEqual(GetSourceDigest());
    }

    /// <summary>Runs <paramref name="read"/> on the eager projection of the committed revision.
    /// The reader stays valid for the call even if a commit or close replaces the projection.</summary>
    internal T WithProjection<T>(Func<IfcModel, T> read, CancellationToken cancellationToken)
    {
        using var projection = GetProjection(cancellationToken);
        cancellationToken.ThrowIfCancellationRequested();
        return read(projection.Reader);
    }

    public JsonElement QueryAnalytic(ReadOnlySpan<ulong> expressIds, AnalyticKinds kinds) =>
        QueryAnalytic(expressIds, kinds, default);

    /// <summary>Queries the committed revision, including edited and created content. Cancellation is
    /// checked while obtaining the projection and before and after the eager query.</summary>
    public JsonElement QueryAnalytic(ReadOnlySpan<ulong> expressIds, AnalyticKinds kinds = AnalyticKinds.All,
        CancellationToken cancellationToken = default)
    {
        using var projection = GetProjection(cancellationToken);
        cancellationToken.ThrowIfCancellationRequested();
        var result = projection.Reader.QueryAnalytic(expressIds, kinds);
        cancellationToken.ThrowIfCancellationRequested();
        return result;
    }

    public JsonElement GetGeoreferencing() => GetGeoreferencing(default);

    /// <summary>Reads the committed revision's georeferencing. Cancellation is checked while obtaining the
    /// projection and before and after the eager query.</summary>
    public JsonElement GetGeoreferencing(CancellationToken cancellationToken)
    {
        using var projection = GetProjection(cancellationToken);
        cancellationToken.ThrowIfCancellationRequested();
        var result = projection.Reader.GetGeoreferencing();
        cancellationToken.ThrowIfCancellationRequested();
        return result;
    }

    public IfcPreparedGeometry PrepareGeometry(GeometryOptions? options = null, CancellationToken cancellationToken = default)
    {
        using var projection = GetProjection(cancellationToken);
        var prepared = projection.Reader.PrepareGeometry(options, cancellationToken);
        prepared.Provenance = new(projection.Revision, this);
        return prepared;
    }

    public IfcGeometryBatches PrepareGeometryBatches(GeometryOptions? options = null, GeometryBatchOptions? batches = null,
        CancellationToken cancellationToken = default)
    {
        using var projection = GetProjection(cancellationToken);
        var prepared = projection.Reader.PrepareGeometryBatches(options, batches, cancellationToken);
        prepared.Provenance = new(projection.Revision, this);
        return prepared;
    }
}
