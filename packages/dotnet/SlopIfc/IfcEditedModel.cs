using System.Text;
using System.Text.Json;

namespace SlopIfc;

public enum IfcEditLifecycle : uint { Editing = 1, Closed = 2, Frozen = 3 }

/// <summary>Native edit state. An applied edited model is <see cref="IfcEditLifecycle.Frozen"/> at its
/// published revision; <see cref="Dirty"/> says its content differs from the source. Its saved revision never moves.</summary>
public record IfcEditState(IfcEditLifecycle Lifecycle, bool Dirty, ulong Revision, ulong SavedRevision,
    ulong EntityCount, ulong RequestedBytes, ulong PeakRequestedBytes)
{
    public ulong StorageGeneration { get; init; }
    public ulong OwnerGeneration { get; init; }
    public ulong SlotHighWater { get; init; }
    public ulong UndoCount { get; init; }
    public ulong RedoCount { get; init; }
}

/// <summary>What GetState reports: the edit state plus <see cref="HistoryBytes"/>, the bytes that undo, redo and
/// superseded records retain. Mutation results leave it out, because counting it walks the whole history.</summary>
public sealed record IfcModelState : IfcEditState
{
    internal IfcModelState(IfcEditState state, ulong historyBytes) : base(state) => HistoryBytes = historyBytes;
    public ulong HistoryBytes { get; }
}

/// <summary>A property found by set and property name. <see cref="Inherited"/> means the product reads it from its type.</summary>
public sealed record IfcPropertyMatch(ulong PropertySetId, ulong PropertyId, bool Inherited);

public sealed record IfcReferenceIndexInfo(bool Present, ulong SegmentBytes, ulong DeltaBytes, ulong FilterBytes,
    ulong CoveredTargets, ulong Edges, ulong BuildPeak)
{
    public bool ScanMode { get; init; }
    public bool LazyBuildDeferred { get; init; }
    public ulong LazyBuildFallbacks { get; init; }
    public ulong FallbackScans { get; init; }
    public ulong ScannedBodies { get; init; }
    public ulong LinkOperations { get; init; }
}

public enum IfcPublication : uint { Installed = 1, InstalledNotAcknowledged = 2, Superseded = 3, Current = 4, Unverified = 5 }
public enum IfcIdentityStrength : uint { None = 0, FileId = 1, PathAndDigest = 2 }

public sealed record IfcPublishTimings(TimeSpan Produce, TimeSpan Flush, TimeSpan Queue, TimeSpan Replace,
    TimeSpan Verify, TimeSpan Slot, ulong VerifiedBytes)
{
    public TimeSpan Mark { get; init; }
}

/// <summary>The outcome of a delivery-only export. There is no receipt: nothing was acknowledged,
/// and the edited model's saved revision and dirty flag are unchanged.</summary>
public sealed record IfcExportOutcome(IfcPublication Publication, IfcEditErrorCode Cause, ulong Revision,
    ulong ByteCount, byte[] Sha256, string ResolvedPath, IfcIdentityStrength IdentityStrength, IfcPublishTimings Timings)
{
    public ulong Generation { get; init; }
    /// <summary>Volume and 16 file ID bytes in the native coordinator's hexadecimal spelling, when available.</summary>
    public string? InstalledIdentity { get; init; }
    public string? CurrentIdentity { get; init; }
}

public sealed record IfcExportOptions
{
    /// <summary>The destination must still resolve to this key (both resolutions), or the export
    /// returns DestinationChanged and leaves no temporary.</summary>
    public IfcDestinationKey? ExpectedKey { get; init; }
    /// <summary>SHA-256 the current destination must have under the slot before install, or
    /// DestinationContentChanged. Exclusive with <see cref="NoReplace"/>.</summary>
    public byte[]? ExpectedDestinationDigest { get; init; }
    /// <summary>Install only if the destination is absent.</summary>
    public bool NoReplace { get; init; }
    /// <summary>Post-install verification bound; null uses the native 30-second default. Must be
    /// positive; a fraction of a millisecond rounds up.</summary>
    public TimeSpan? VerificationTimeout { get; init; }
}

/// <summary>An owned destination key from the publisher's own resolution (#379 <c>path_identity</c>).</summary>
public sealed class IfcDestinationKey : IDisposable
{
    internal EditPathIdentityHandle Handle { get; }
    public IfcIdentityStrength Strength { get; }
    public bool Exists { get; }
    public string ResolvedPath { get; }
    public string CanonicalParent { get; }
    public string CanonicalLeaf { get; }
    // The key fields exactly as the native coordinator compares them (`Destination.sameKey`).
    private readonly byte[] leafKey, parentPathKey, parentIdentity;
    private unsafe IfcDestinationKey(EditPathIdentityHandle handle)
    {
        Handle = handle;
        EditPathIdentityView view;
        EditNative.CheckView(EditNative.PathIdentityView(handle, &view, (uint)sizeof(EditPathIdentityView)));
        Strength = (IfcIdentityStrength)view.IdentityStrength;
        Exists = view.Exists != 0;
        ResolvedPath = Native.Decode(view.ResolvedPath);
        CanonicalParent = Native.Decode(view.CanonicalParent);
        CanonicalLeaf = Native.Decode(view.CanonicalLeaf);
        leafKey = Native.ReadSpan<byte>(view.CanonicalLeaf).ToArray();
        parentPathKey = Native.ReadSpan<byte>(view.CanonicalParent).ToArray();
        parentIdentity = new byte[24];
        BitConverter.TryWriteBytes(parentIdentity.AsSpan(0, 8), view.ParentIdentity.Volume);
        new ReadOnlySpan<byte>(view.ParentIdentity.File, 16).CopyTo(parentIdentity.AsSpan(8));
        if (Exists)
        {
            var entry = new byte[24];
            BitConverter.TryWriteBytes(entry.AsSpan(0, 8), view.FileIdentity.Volume);
            new ReadOnlySpan<byte>(view.FileIdentity.File, 16).CopyTo(entry.AsSpan(8));
            if (entry.AsSpan(8).IndexOfAnyExcept((byte)0) >= 0) EntryIdentity = entry;
        }
    }

    /// <summary>The existing entry's volume serial number and file ID (24 bytes, as
    /// <see cref="FileHandleIdentity.Of"/> reads them from a handle), or null when the destination
    /// does not exist or the provider gives no file ID.</summary>
    internal byte[]? EntryIdentity { get; }

    /// <summary>Whether both keys name one destination slot, by the native coordinator's own rule:
    /// the same leaf key, and the same parent file ID when this key is strong, or, when both are
    /// weak, the same canonical parent path. Spellings of one destination (short names, case
    /// variants, relative paths, junctions, SUBST drives) give equal strong keys. On a weak
    /// provider aliases can give different keys.</summary>
    public bool SameKey(IfcDestinationKey other)
    {
        ArgumentNullException.ThrowIfNull(other);
        if (!leafKey.AsSpan().SequenceEqual(other.leafKey)) return false;
        if (Strength == IfcIdentityStrength.FileId)
            return other.Strength == IfcIdentityStrength.FileId && parentIdentity.AsSpan().SequenceEqual(other.parentIdentity);
        return other.Strength != IfcIdentityStrength.FileId && parentPathKey.AsSpan().SequenceEqual(other.parentPathKey);
    }
    public static unsafe IfcDestinationKey Identify(string path)
    {
        ArgumentException.ThrowIfNullOrEmpty(path);
        EditNative.EnsureFeatures();
        var name = Encoding.UTF8.GetBytes(path);
        fixed (byte* p = name)
        {
            var status = EditNative.PathIdentity(p, (ulong)name.Length, out var identity, out var error);
            EditNative.Check(status, error);
            var handle = new EditPathIdentityHandle(identity);
            try { return new(handle); }
            catch { handle.Dispose(); throw; }
        }
    }
    public void Dispose() => Handle.Dispose();
}

/// <summary>Synchronous reads of an edit handle into owned managed values.</summary>
internal static unsafe class EditReads
{
    internal static byte[] SourceDigest(EditModelHandle handle)
    {
        using var lease = handle.Lease();
        var status = EditNative.GetSourceDigest(handle, out var result, out var error);
        using var owned = new EditResult(result);
        EditNative.Check(status, error);
        return owned.Bytes().ToArray();
    }
    internal static string Schema(EditModelHandle handle)
    {
        using var lease = handle.Lease();
        var status = EditNative.GetSchema(handle, out var result, out var error);
        using var owned = new EditResult(result);
        EditNative.Check(status, error);
        return Encoding.UTF8.GetString(owned.Bytes());
    }
    internal static EditState NativeState(EditModelHandle handle) => StateView(handle).State;
    private static EditResultView StateView(EditModelHandle handle)
    {
        using var lease = handle.Lease();
        var status = EditNative.GetState(handle, out var result, out var error);
        using var owned = new EditResult(result);
        EditNative.Check(status, error);
        return owned.View();
    }
    internal static IfcModelState State(EditModelHandle handle)
    {
        var view = StateView(handle);
        return new(CopyState(view.State), view.HistoryBytes);
    }
    internal static IfcEditState CopyState(EditState s) => new((IfcEditLifecycle)s.Lifecycle, s.Dirty != 0, s.Revision, s.SavedRevision, s.EntityCount,
            s.RequestedBytes, s.PeakRequestedBytes)
        {
            StorageGeneration = s.StorageGeneration, OwnerGeneration = s.OwnerGeneration, SlotHighWater = s.SlotHighWater,
            UndoCount = s.UndoCount, RedoCount = s.RedoCount,
        };
    internal static JsonDocument Json(EditResult result) =>
        JsonDocument.Parse(Native.Copy<byte>(result.View().Bytes), new JsonDocumentOptions { MaxDepth = 256 });
}

/// <summary>The immutable result of one Apply: an ordinary reader over its frozen overlay.
/// It has no mutating member. Geometry, analytics and georeferencing read the unedited base when the
/// publication left geometry alone, and otherwise a projection of this model's own bytes. Reads may
/// run on any thread; disposal waits for reads in flight and never affects the base or sibling models.</summary>
public sealed partial class IfcEditedModel : IIfcReader
{
    private readonly EditBaseCore core;
    private readonly EditModelHandle handle;
    private int disposed;
    private readonly EditReader reader;
    private readonly object projectionGate = new();
    private readonly SemaphoreSlim projectionBuild = new(1, 1);
    private IfcModel? projection;

    /// <summary>The report of the Apply that produced this model.</summary>
    public IfcApplyReport Report { get; }

    internal IfcEditedModel(EditBaseCore core, EditModelHandle handle, IfcApplyReport report)
    {
        this.core = core; this.handle = handle; Report = report; reader = new(handle, immutable: true);
    }

    private HandleLease Lease()
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref disposed) != 0, this);
        return handle.Lease();
    }

    public bool IsDisposed => Volatile.Read(ref disposed) != 0;

    /// <summary>Acquires a new view of the applied revision. Dispose the returned view.</summary>
    /// <remarks>Every read acquires a native snapshot pin. Each owner has eight snapshot slots.
    /// Dispose every result, and never chain a read such as <c>edited.View.Stamp</c>.</remarks>
    public IfcEditView View => IfcEditView.Acquire(handle, () => IsDisposed, IfcViewSelector.Current);

    /// <summary>Releases the overlay after reads in flight finish, and this model's base reference.</summary>
    /// <remarks>Waits until comparisons have released their pins on this owner and their peers.
    /// An interrupted wait finishes draining the leases before rethrowing <see cref="ThreadInterruptedException"/>.</remarks>
    /// <exception cref="IfcCompareException">Called synchronously from a Compare admission callback.
    /// The code is <see cref="IfcEditErrorCode.InvalidState"/>.</exception>
    public void Dispose()
    {
        EditNative.CheckCloseAllowed();
        var interrupt = new CloseInterrupt();
        var releaseCore = Interlocked.Exchange(ref disposed, 1) == 0;
        try { handle.CloseOwner(ref interrupt); }
        finally
        {
            IfcModel? owned;
            interrupt.Enter(projectionGate);
            try { owned = projection; projection = null; }
            finally { Monitor.Exit(projectionGate); }
            owned?.Dispose();
            if (releaseCore) core.Release(ref interrupt);
        }
        interrupt.Rethrow();
    }

    public string Schema { get { using var lease = Lease(); return core.Schema; } }
    public ulong Count => reader.Count;
    public IfcGeometryRevision GeometryRevision
    {
        get { var state = GetState(); return new(state.OwnerGeneration, state.Revision); }
    }
    public IfcModelState GetState() { using var lease = Lease(); return EditReads.State(handle); }
    /// <summary>SHA-256 of the base's opening bytes (M5 <c>getSourceDigest</c>); applying edits never changes it.</summary>
    public byte[] GetSourceDigest() { using var lease = Lease(); return EditReads.SourceDigest(handle); }

    public IReadOnlyList<IfcTypeSummary> GetTypeCounts(CancellationToken cancellationToken = default, Action<ulong, ulong>? progress = null) =>
        reader.GetTypeCounts(cancellationToken, progress);

    public IfcOpenDiagnostics GetOpenDiagnostics() => reader.GetOpenDiagnostics();
    public IfcEntityRef EntityAt(ulong index) => reader.EntityAt(index);
    public IfcEntityRef? Find(ulong expressId) => reader.Find(expressId);
    public IfcEntityRef? FindByGuid(string guid) => reader.FindByGuid(guid);
    public IReadOnlyList<IfcEntityRef> QueryType(string typeName, bool includeSubtypes = true) => reader.QueryType(typeName, includeSubtypes);
    public IfcMetadata ProjectMetadata(ReadOnlySpan<ulong> expressIds, CancellationToken cancellationToken = default) =>
        reader.ProjectMetadata(expressIds, cancellationToken);
    /// <summary>The authored properties, quantities, materials and project units of the selected products as records, decoded from semantic binary format 1.</summary>
    public IfcSemanticBatch QuerySemanticBatch(ReadOnlySpan<ulong> expressIds, bool includeType = true, CancellationToken cancellationToken = default) =>
        reader.QuerySemanticBatch(expressIds, includeType, cancellationToken);
    public IfcPropertyMatch? FindPropertyByName(ulong expressId, string propertySet, string property) =>
        reader.FindPropertyByName(expressId, propertySet, property);
    public IReadOnlyList<IfcPropertyMatch?> FindPropertiesByName(ReadOnlySpan<ulong> expressIds, string propertySet, string property) =>
        reader.FindPropertiesByName(expressIds, propertySet, property);
    public ulong[] VisiblePropertyUsers(ulong propertySet, ulong property, CancellationToken cancellationToken = default) =>
        reader.VisiblePropertyUsers(propertySet, property, cancellationToken);
    public ulong VisiblePropertyUserCount(ulong propertySet, ulong property, CancellationToken cancellationToken = default) =>
        reader.VisiblePropertyUserCount(propertySet, property, cancellationToken);
    public IfcReferenceIndexInfo PrepareReferenceIndex(ulong capBytes = 0, CancellationToken cancellationToken = default) =>
        reader.PrepareReferenceIndex(capBytes, cancellationToken);

    // Base reads are sound only while the publication left geometry alone. A scalar can still
    // affect geometry (a storey's Elevation), and so does E9's DeleteElement; such a publication
    // renders from an eager projection of its own bytes, built once and owned by this model.
    private IfcModel GeometryReader(CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(IsDisposed, this);
        if (!Report.GeometryChanged) return core.Eager();
        lock (projectionGate)
        {
            ObjectDisposedException.ThrowIf(IsDisposed, this);
            if (projection is { } cached) return cached;
        }
        projectionBuild.Wait(cancellationToken);
        try
        {
            lock (projectionGate)
            {
                ObjectDisposedException.ThrowIf(IsDisposed, this);
                if (projection is { } cached) return cached;
            }
            var built = OpenProjection(cancellationToken);
            try
            {
                lock (projectionGate)
                {
                    ObjectDisposedException.ThrowIf(IsDisposed, this);
                    projection = built;
                    built = null;
                    return projection;
                }
            }
            finally { built?.Dispose(); }
        }
        finally { projectionBuild.Release(); }
    }

    private unsafe IfcModel OpenProjection(CancellationToken cancellationToken)
    {
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var options = EditOptions.Create(cancellation.Pointer);
        var status = EditNative.SaveBuffered(handle, &options, out var result, out var save, out var error);
        using var owned = new EditResult(result);
        try
        {
            EditNative.Check(status, error, cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            return IfcModel.Open(Native.ReadSpan<byte>(owned.View().Bytes));
        }
        finally { if (save != 0) EditNative.ReleaseSave(save); }
    }

    // Memory: the first unaffected read makes the base core hold a full buffered copy of the source
    // and a second, eager parse of it, for as long as the base or any edited model over it is alive.
    // A geometry-changed model instead holds one eager parse of its own bytes until it is disposed.

    /// <summary>Analytic geometry of this model. The first read opens an eager reader: of the base
    /// when <see cref="IfcApplyReport.GeometryChanged"/> is clear, else of this model's own bytes.</summary>
    public JsonElement QueryAnalytic(ReadOnlySpan<ulong> expressIds, AnalyticKinds kinds = AnalyticKinds.All, CancellationToken cancellationToken = default) =>
        GeometryReader(cancellationToken).QueryAnalytic(expressIds, kinds, cancellationToken);
    /// <summary>Georeferencing of this model, read as <see cref="QueryAnalytic"/> is.</summary>
    public JsonElement GetGeoreferencing() => GeometryReader().GetGeoreferencing();
    /// <summary>Geometry of this model, read as <see cref="QueryAnalytic"/> is. Express IDs are this
    /// model's. When geometry is unchanged, entity references the reader reaches read base values;
    /// read edited values from this model.</summary>
    public IfcPreparedGeometry PrepareGeometry(GeometryOptions? options = null, CancellationToken cancellationToken = default)
    {
        var revision = GeometryRevision;
        var geometry = GeometryReader(cancellationToken).PrepareGeometry(options, cancellationToken);
        geometry.Provenance = new(revision);
        return geometry;
    }
    /// <summary>Batched geometry of this model, read as <see cref="PrepareGeometry"/> is.</summary>
    public IfcGeometryBatches PrepareGeometryBatches(GeometryOptions? options = null, GeometryBatchOptions? batches = null, CancellationToken cancellationToken = default)
    {
        var revision = GeometryRevision;
        var geometry = GeometryReader(cancellationToken).PrepareGeometryBatches(options, batches, cancellationToken);
        geometry.Provenance = new(revision);
        return geometry;
    }
    /// <summary>The eager reader geometry reads use, for bindings that pair it with prepared geometry.</summary>
    internal IfcModel GeometryModel => GeometryReader();
    internal IfcModel GetGeometryModel(CancellationToken cancellationToken) => GeometryReader(cancellationToken);
    /// <summary>Validates base-equivalent content with the legacy validator. Edited content returns
    /// UnsupportedOperation until overlay validation ships: validate the exported file instead.</summary>
    public JsonElement Validate(uint maxDiagnostics = 1000, ulong? workBudget = null, CancellationToken cancellationToken = default)
    {
        if (GetState().Dirty)
            throw new IfcEditException(IfcEditErrorCode.UnsupportedOperation, "Validation of edited content waits on M4; validate the exported file.");
        return core.Eager().Validate(maxDiagnostics, workBudget, cancellationToken);
    }

    // ------------------------------------------------------------ named helper reads (M5 PR 2 rows)

    // ------------------------------------------------------------ output

    /// <summary>Streams the edited bytes into <paramref name="destination"/> in 64 KiB chunks, with one
    /// managed copy in flight. Nothing is acknowledged. Returns the byte count.</summary>
    public unsafe ulong WriteTo(Stream destination, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(destination);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var options = EditOptions.Create(cancellation.Pointer);
        var status = EditNative.SaveBegin(handle, 65536, &options, out var save, out var error);
        EditNative.Check(status, error, cancellationToken);
        try
        {
            ulong written = 0;
            while (true)
            {
                cancellationToken.ThrowIfCancellationRequested();
                status = EditNative.SaveNext(save, out var chunk, out error);
                using var owned = new EditResult(chunk);
                EditNative.Check(status, error, cancellationToken);
                if (chunk == 0) return written;
                var view = owned.View();
                var bytes = Native.ReadSpan<byte>(view.Bytes);
                destination.Write(bytes);
                written += (ulong)bytes.Length;
                status = EditNative.SaveAccept(save, view.Ordinal, out error);
                EditNative.Check(status, error, cancellationToken);
            }
        }
        finally { EditNative.ReleaseSave(save); }
    }

    /// <summary>Writes the edited bytes to <paramref name="path"/> with M5's temporary, destination slot
    /// and atomic install, in delivery-only mode: no receipt, no acknowledgement, and this model's
    /// saved revision and dirty flag are unchanged. An installed but unverified publication returns
    /// <see cref="IfcPublication.Unverified"/>; every other failure throws.</summary>
    public IfcExportOutcome Export(string path, IfcExportOptions? options = null, CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrEmpty(path);
        ObjectDisposedException.ThrowIf(Volatile.Read(ref disposed) != 0, this);
        return ExportDelivery(handle, path, options, cancellationToken);
    }

    /// <summary>Delivery-only path publication of any edit handle (an applied overlay, or a live
    /// session attached to an eager reader's opening bytes): no receipt, nothing marked.</summary>
    internal static unsafe IfcExportOutcome ExportDelivery(EditModelHandle handle, string path, IfcExportOptions? options, CancellationToken cancellationToken)
    {
        ArgumentException.ThrowIfNullOrEmpty(path);
        options ??= new();
        var digest = options.ExpectedDestinationDigest;
        if (digest is not null && digest.Length != 32) throw new ArgumentException("A destination digest is 32 bytes.", nameof(options));
        if (digest is not null && options.NoReplace) throw new ArgumentException("NoReplace and an expected destination digest are exclusive.", nameof(options));
        if (options.VerificationTimeout is { } bound && (bound <= TimeSpan.Zero || Math.Ceiling(bound.TotalMilliseconds) > uint.MaxValue))
            throw new ArgumentOutOfRangeException(nameof(options), bound, "VerificationTimeout must be positive and at most uint.MaxValue milliseconds.");
        var name = Encoding.UTF8.GetBytes(path);
        using var lease = handle.Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var native = EditOptions.Create(cancellation.Pointer);
        if (options.NoReplace) native.Flags |= EditNative.NoReplace;
        if (options.VerificationTimeout is { } timeout)
            native.VerificationTimeoutMs = (uint)Math.Ceiling(timeout.TotalMilliseconds);
        var key = options.ExpectedKey?.Handle;
        var keyAdded = false;
        try
        {
            key?.DangerousAddRef(ref keyAdded);
            nint outcome;
            uint status;
            nint error;
            fixed (byte* p = name) fixed (byte* expected = digest)
                status = EditNative.SavePublishPathEx(handle, p, (ulong)name.Length, &native,
                    key?.DangerousGetHandle() ?? 0, expected, EditNative.PathDeliveryOnly, out outcome, null, out error);
            try
            {
                if (outcome != 0 && status is 0 or (uint)IfcEditErrorCode.DestinationUnverified)
                {
                    if (error != 0) EditNative.ErrorRelease(error);
                    return Outcome(outcome);
                }
                EditNative.Check(status, error, cancellationToken);
                throw new IfcException("Export returned no outcome.");
            }
            finally { if (outcome != 0) EditNative.PathOutcomeRelease(outcome); }
        }
        finally { if (keyAdded) key!.DangerousRelease(); }
    }

    internal static unsafe IfcExportOutcome Outcome(nint outcome)
    {
        EditPathOutcomeView view;
        EditNative.CheckView(EditNative.PathOutcomeView(outcome, &view, (uint)sizeof(EditPathOutcomeView)));
        var sha = new byte[32];
        for (var i = 0; i < 32; i++) sha[i] = view.Sha256[i];
        static TimeSpan Ns(ulong ns) => TimeSpan.FromTicks((long)(ns / 100));
        var t = view.Timings;
        return new((IfcPublication)view.Publication, (IfcEditErrorCode)view.Cause, view.Revision, view.ByteCount, sha,
            Native.Decode(view.ResolvedPath), (IfcIdentityStrength)view.IdentityStrength,
            new(Ns(t.ProduceNs), Ns(t.FlushNs), Ns(t.QueueNs), Ns(t.ReplaceNs), Ns(t.VerifyNs), Ns(t.SlotNs), t.VerifiedBytes)
            { Mark = Ns(t.MarkNs) })
        {
            Generation = view.Generation,
            InstalledIdentity = FileIdentity(view.InstalledIdentity, required: false),
            CurrentIdentity = view.HasCurrentIdentity != 0 ? FileIdentity(view.CurrentIdentity, required: true) : null,
        };

        static string? FileIdentity(EditFileIdentity identity, bool required)
        {
            var file = new ReadOnlySpan<byte>(identity.File, 16);
            return !required && identity.Volume == 0 && file.IndexOfAnyExcept((byte)0) < 0
                ? null : $"{identity.Volume:x16}:{Convert.ToHexString(file).ToLowerInvariant()}";
        }
    }


}
