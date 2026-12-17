namespace SlopIfc.Grasshopper.Services;

public sealed partial class ModelSession
{
    internal void TrackSnapshot(Guid consumer, string? key) => Snapshots.Track(this, consumer, key);

    internal GeometrySnapshot Snapshot(GeometryOptions options, string key, Guid consumer, CancellationToken token) =>
        ReadGeometry((reader, cancellation) => Snapshots.Get(reader, this, options, key, consumer, cancellation), token);
}

internal sealed class GeometrySnapshotCache
{
    private const int SnapshotCapacity = 2;
    private const long SnapshotByteCapacity = 128 * 1024 * 1024;

    // UI document events only take snapshotGate. They never wait for native preparation.
    private readonly object snapshotGate = new();
    // Siblings can prepare the same key. Serialize preparation while keeping UI tracking independent.
    private readonly SemaphoreSlim preparationGate = new(1, 1);
    private readonly Dictionary<(ModelSession Session, Guid Consumer), string> snapshotConsumers = [];
    private readonly LinkedList<(string Key, GeometrySnapshot Snapshot, long Bytes)> snapshots = new();
    private long snapshotBytes;

    internal void Track(ModelSession session, Guid consumer, string? key)
    {
        lock (snapshotGate)
        {
            var owner = (session, consumer);
            if (snapshotConsumers.TryGetValue(owner, out var previous) && previous == key) return;
            if (key is null || !session.IsAlive) snapshotConsumers.Remove(owner);
            else snapshotConsumers[owner] = key;
            if (previous is not null) EvictUnused(previous);
        }
    }

    internal GeometrySnapshot Get(IIfcReader reader, ModelSession session, GeometryOptions options, string key, Guid consumer,
        CancellationToken cancellation)
    {
        var owner = (session, consumer);
        preparationGate.Wait(cancellation);
        try
        {
            cancellation.ThrowIfCancellationRequested();
            var revision = reader.GeometryRevision;
            LinkedListNode<(string Key, GeometrySnapshot Snapshot, long Bytes)>? previous = null;
            lock (snapshotGate)
            {
                CheckTracked(owner, key, cancellation);
                for (var node = snapshots.First; node is not null; node = node.Next)
                {
                    if (node.Value.Key != key) continue;
                    var cached = node.Value.Snapshot;
                    if (cached.OwnerGeneration != revision.OwnerGeneration) continue;
                    if (cached.RenderedRevision == revision.Revision)
                    {
                        snapshots.Remove(node);
                        snapshots.AddFirst(node);
                        return cached;
                    }
                    previous = node;
                    break;
                }
            }

            long bytes = 0;
            GeometrySnapshot snapshot;
            try
            {
                using var prepared = reader.PrepareGeometry(options, cancellation);
                cancellation.ThrowIfCancellationRequested();
                snapshot = prepared.CopySnapshot(size =>
                {
                    bytes = size + 2L * key.Length;
                    lock (snapshotGate)
                    {
                        // The previous render remains owned until this copy succeeds.
                        while (snapshotBytes + bytes > SnapshotByteCapacity)
                        {
                            var last = snapshots.Last;
                            if (last == previous) last = last?.Previous;
                            if (last is null) break;
                            EvictSnapshot(last);
                        }
                    }
                });
            }
            catch (IfcEditException error) when (error.Code == IfcEditErrorCode.UnsupportedOperation && previous is not null)
            {
                cancellation.ThrowIfCancellationRequested();
                var current = reader.GeometryRevision;
                lock (snapshotGate)
                {
                    CheckTracked(owner, key, cancellation);
                    if (previous.List != snapshots) throw;
                    snapshots.Remove(previous);
                    snapshots.AddFirst(previous);
                    return previous.Value.Snapshot with { ContentRevision = current.Revision, IsStale = true };
                }
            }

            cancellation.ThrowIfCancellationRequested();
            lock (snapshotGate)
            {
                if (session.IsAlive && snapshotConsumers.GetValueOrDefault(owner) == key)
                {
                    if (previous?.List == snapshots) EvictSnapshot(previous);
                    while (snapshots.Count >= SnapshotCapacity) EvictSnapshot(snapshots.Last!);
                    snapshots.AddFirst((key, snapshot, bytes));
                    snapshotBytes += bytes;
                }
            }
            return snapshot;
        }
        finally { preparationGate.Release(); }
    }

    private void CheckTracked((ModelSession Session, Guid Consumer) owner, string key, CancellationToken token)
    {
        if (!owner.Session.IsAlive || snapshotConsumers.GetValueOrDefault(owner) != key)
            throw new OperationCanceledException("The Geometry request changed.", token);
    }

    private void EvictUnused(string key)
    {
        if (snapshotConsumers.ContainsValue(key)) return;
        for (var node = snapshots.First; node is not null; node = node.Next)
        {
            if (node.Value.Key != key) continue;
            EvictSnapshot(node);
            return;
        }
    }

    private void EvictSnapshot(LinkedListNode<(string Key, GeometrySnapshot Snapshot, long Bytes)> node)
    {
        snapshotBytes -= node.Value.Bytes;
        snapshots.Remove(node);
    }

    internal void Remove(ModelSession session)
    {
        lock (snapshotGate)
        {
            foreach (var owner in snapshotConsumers.Keys.Where(owner => ReferenceEquals(owner.Session, session)).ToArray())
            {
                snapshotConsumers.Remove(owner, out var key);
                EvictUnused(key!);
            }
        }
    }
}
