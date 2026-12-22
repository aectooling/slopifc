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
            lock (snapshotGate)
            {
                CheckTracked(owner, key, cancellation);
                for (var node = snapshots.First; node is not null; node = node.Next)
                {
                    if (node.Value.Key != key) continue;
                    snapshots.Remove(node);
                    snapshots.AddFirst(node);
                    return node.Value.Snapshot;
                }
            }

            long bytes = 0;
            using var prepared = reader.PrepareGeometry(options, cancellation);
            cancellation.ThrowIfCancellationRequested();
            var snapshot = prepared.CopySnapshot(size =>
            {
                bytes = size + 2L * key.Length;
                lock (snapshotGate)
                    while (snapshotBytes + bytes > SnapshotByteCapacity && snapshots.Last is { } last) EvictSnapshot(last);
            });

            cancellation.ThrowIfCancellationRequested();
            lock (snapshotGate)
            {
                if (session.IsAlive && snapshotConsumers.GetValueOrDefault(owner) == key)
                {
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
