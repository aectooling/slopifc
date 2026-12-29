using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace SlopIfc;

public enum IfcEditSchema : uint { Ifc4 = 0, Ifc2X3 = 1, Ifc4X3 = 2 }
public enum IfcEditBaseline : uint { Original, Saved }
public enum IfcReferenceRole : uint { Property, Set, Type, Product, AssignedType, All }
public sealed record IfcOpenDiagnostics(uint OpaqueCount, IReadOnlyList<string> OpaqueTypes);

public sealed record IfcRevisionChange(ulong Revision, bool SemanticsChanged, bool GeometryChanged,
    IReadOnlyList<ulong> TouchedIds, ulong EntityCount, ulong SlotHighWater);

public sealed record IfcHistoryPreflight(bool Fits, ulong NeededBytes, ulong AvailableBytes, ulong LiveBytes, ulong ReclaimableBytes);
public sealed record IfcProductRoute(ulong ProductId, ulong PropertySetId, ulong PropertyId);
public sealed record IfcCreatedEntity(ulong Id, string GlobalId);
public sealed record IfcBootstrapIds(ulong Project, ulong Units, ulong ModelContext, ulong BodyContext, ulong AxisContext,
    ulong Site, ulong Building, ulong Storey, ulong OwnerHistory);
public sealed record IfcCreatedIds(ulong FirstId, ulong RecordCount, ulong MapId, IReadOnlyList<ulong> RowIds,
    IfcBootstrapIds Bootstrap, ulong UpperBound, ulong BodyBytes)
{
    /// <summary>Local placements in row order for products and storeys. Empty for other builders.</summary>
    public IReadOnlyList<ulong> PlacementIds { get; init; } = [];
}
public sealed record IfcMutationResult(IfcEditState State, IfcRevisionChange Change)
{
    public ulong Revision => Change.Revision;
    public ulong PropertySetId { get; init; }
    public bool Applied { get; init; } = true;
    public IReadOnlyList<IfcProductRoute> Routes { get; init; } = [];
    public IReadOnlyList<ulong> RemovedIds { get; init; } = [];
    public IReadOnlyList<ulong> UpdatedIds { get; init; } = [];
    /// <summary>Sorted unique products that lost a direct decomposition or port owner.
    /// Null for other operations and older native libraries, empty when none survived.</summary>
    public IReadOnlyList<ulong>? SurvivingPartIds { get; init; }
    public IReadOnlyList<IfcCreatedEntity> Created { get; init; } = [];
    public IfcCreatedIds? CreatedIds { get; init; }
}

public enum IfcRecordChangeKind : uint { Modified, Added, Removed }
public sealed record IfcAttributeChange(uint Index, string? Before, string? After);
public sealed record IfcRecordChange(ulong ExpressId, IfcRecordChangeKind Kind, string? Before, string? After,
    bool GeometryChanged, IReadOnlyList<IfcAttributeChange> Attributes);
public sealed record IfcEditDiff(IfcEditBaseline Baseline, ulong Revision, ulong BaselineRevision,
    IReadOnlyList<IfcRecordChange> Records, bool HeaderChanged);

/// <summary>A live edit owner. Reads resolve committed content and return owned managed values.</summary>
public sealed partial class IfcEditModel : IIfcReader
{
    private readonly EditModelHandle handle;
    private readonly EditReader reader;

    private IfcEditModel(EditModelHandle handle)
    {
        this.handle = handle;
        reader = new(handle, immutable: false);
    }

    internal EditModelHandle Handle => handle;
    /// <summary>Delivery-only path publication, as <see cref="IfcEditedModel.Export"/>:
    /// this session's saved revision and dirty flag are unchanged.</summary>
    internal IfcExportOutcome ExportDelivery(string path, IfcExportOptions? options, CancellationToken cancellationToken) =>
        IfcEditedModel.ExportDelivery(handle, path, options, cancellationToken);
    internal HandleLease Lease() => handle.Lease();
    public bool IsClosed => handle.IsClosing || handle.IsClosed || IsNativeClosed();
    private bool IsNativeClosed()
    {
        try
        {
            using var lease = Lease();
            return EditNative.IsClosed(handle) != 0;
        }
        catch (ObjectDisposedException) { return true; }
    }
    /// <summary>Closes the model and its comparisons.</summary>
    /// <remarks>Waits until comparisons have released their pins on this owner and their peers.
    /// An interrupted wait finishes draining the leases before rethrowing <see cref="ThreadInterruptedException"/>.</remarks>
    /// <exception cref="IfcCompareException">Called synchronously from a Compare admission callback.
    /// The code is <see cref="IfcEditErrorCode.InvalidState"/>.</exception>
    public void Dispose()
    {
        EditNative.CheckCloseAllowed();
        var interrupt = new CloseInterrupt();
        try { handle.CloseOwner(ref interrupt); }
        finally { ClearProjection(ref interrupt); }
        interrupt.Rethrow();
    }

    public static IfcEditModel Open(string path, ulong memoryCapBytes = 0, CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrEmpty(path);
        return OpenCore(Encoding.UTF8.GetBytes(path), true, memoryCapBytes, cancellationToken);
    }

    public static IfcEditModel Open(ReadOnlySpan<byte> bytes, ulong memoryCapBytes = 0, CancellationToken cancellationToken = default) =>
        OpenCore(bytes, false, memoryCapBytes, cancellationToken);

    private static unsafe IfcEditModel OpenCore(ReadOnlySpan<byte> bytes, bool path, ulong memoryCapBytes, CancellationToken token)
    {
        Require(0x3F);
        using var cancellation = new EditCancellation(token);
        var options = Options(cancellation);
        options.MemoryCapBytes = memoryCapBytes;
        fixed (byte* data = bytes)
        {
            var length = (ulong)bytes.Length;
            var status = path
                ? EditNative.OpenPath(data, length, &options, out var model, out var error)
                : EditNative.OpenBytes(data, length, &options, out model, out error);
            return OpenResult(status, model, error, token);
        }
    }

    internal static IfcEditModel Attach(ModelHandle source, ulong memoryCapBytes, CancellationToken token)
    {
        var status = AttachNative(source, memoryCapBytes, token, out var model, out var error);
        return OpenResult(status, model, error, token);
    }

    /// <summary>Native hybrid attach. On success the returned model holds a reference on
    /// <paramref name="source"/> that its final native release returns, so disposing the eager
    /// reader never invalidates the attached store.</summary>
    internal static unsafe uint AttachNative(ModelHandle source, ulong memoryCapBytes, CancellationToken token, out nint model, out nint error)
    {
        Require(1UL << 29);
        using var cancellation = new EditCancellation(token);
        var options = Options(cancellation);
        options.MemoryCapBytes = memoryCapBytes;
        var added = false;
        GCHandle context = default;
        try
        {
            source.DangerousAddRef(ref added);
            context = GCHandle.Alloc(source);
            var attach = new EditAttachOptions
            {
                Header = EditHeader.For<EditAttachOptions>(),
                Context = GCHandle.ToIntPtr(context),
                Release = &ReleaseSource,
            };
            var status = EditNative.Attach(source.DangerousGetHandle(), &attach, &options, out model, out error);
            if (status == 0)
            {
                context = default;
                added = false;
            }
            return status;
        }
        finally
        {
            if (context.IsAllocated) context.Free();
            if (added) source.DangerousRelease();
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void ReleaseSource(nint pointer)
    {
        var context = GCHandle.FromIntPtr(pointer);
        var source = (ModelHandle)context.Target!;
        context.Free();
        source.DangerousRelease();
    }

    private static IfcEditModel OpenResult(uint status, nint model, nint error, CancellationToken token)
    {
        EditNative.Check(status, error, token);
        EditModelHandle? owned = null;
        try { return new(owned = new(model)); }
        catch
        {
            if (owned is null) { EditNative.Close(model); EditNative.Release(model); }
            else owned.Dispose();
            throw;
        }
    }

    public static ulong NativeFeatures => EditNative.AbiVersion() == EditNative.ExpectedAbiVersion ? EditNative.Features() : 0;

    internal static void Require(ulong features)
    {
        if ((NativeFeatures & features) != features)
            throw new IfcEditException(IfcEditErrorCode.UnsupportedOperation, "The loaded SlopIfc native library lacks the requested edit feature.");
    }

    internal static EditOptions Options(EditCancellation cancellation, ulong? expectedRevision = null)
    {
        var options = EditOptions.Create(cancellation.Pointer);
        if (expectedRevision is { } revision)
        {
            options.ExpectedRevision = revision;
            options.Flags = 1;
        }
        return options;
    }

    public string Schema => reader.Schema;
    public ulong Count => reader.Count;
    public IfcModelState GetState() => EditReads.State(handle);
    public byte[] GetSourceDigest() => EditReads.SourceDigest(handle);

    public ulong GetRevision()
    {
        using var lease = Lease();
        var status = EditNative.GetRevision(handle, out var revision, out var error);
        EditNative.Check(status, error);
        return revision;
    }

    public IfcEntityRef? FindElementByGuid(string guid) => FindByGuid(guid);

    public IfcRevisionChange GetChangeSummary()
    {
        using var lease = Lease();
        var status = EditNative.GetChangeSummary(handle, out var result, out var error);
        using var owned = new EditResult(result);
        EditNative.Check(status, error);
        return CopyChange(owned.View().Change);
    }

    public IfcHistoryPreflight CanClearHistory()
    {
        using var lease = Lease();
        var status = EditNative.CanClearHistory(handle, out var result, out var error);
        using var owned = new EditResult(result);
        EditNative.Check(status, error);
        var view = owned.View().Preflight;
        return new(view.Fits != 0, view.Needed, view.Available, view.Live, view.Reclaimable);
    }

    public IfcEditDiff Diff(IfcEditBaseline baseline = IfcEditBaseline.Saved)
    {
        using var lease = Lease();
        var status = EditNative.Diff(handle, (uint)baseline, out var result, out var error);
        using var owned = new EditResult(result);
        EditNative.Check(status, error);
        return DecodeDiff(owned.Bytes().ToArray(), baseline);
    }

    private static IfcEditDiff DecodeDiff(byte[] bytes, IfcEditBaseline baseline)
    {
        using var input = new MemoryStream(bytes, writable: false);
        using var wire = new BinaryReader(input);
        var version = wire.ReadUInt32();
        if (version is not (1 or 2)) throw new IfcException("Unsupported edit diff wire version.");
        var records = new IfcRecordChange[wire.ReadUInt32()];
        var revision = wire.ReadUInt64();
        var baselineRevision = wire.ReadUInt64();
        var headerChanged = version == 2 && wire.ReadUInt32() != 0;
        string? Text()
        {
            var length = wire.ReadUInt32();
            return length == uint.MaxValue ? null : Encoding.UTF8.GetString(wire.ReadBytes(checked((int)length)));
        }
        for (var i = 0; i < records.Length; i++)
        {
            var id = wire.ReadUInt64();
            var kind = (IfcRecordChangeKind)wire.ReadUInt32();
            var geometry = wire.ReadUInt32() != 0;
            var before = Text();
            var after = Text();
            var attributes = new IfcAttributeChange[wire.ReadUInt32()];
            for (var j = 0; j < attributes.Length; j++)
                attributes[j] = new(wire.ReadUInt32(), Text(), Text());
            records[i] = new(id, kind, before, after, geometry, attributes);
        }
        if (input.Position != input.Length) throw new IfcException("Unexpected trailing edit diff data.");
        Array.Sort(records, (left, right) => left.ExpressId.CompareTo(right.ExpressId));
        return new(baseline, revision, baselineRevision, records, headerChanged);
    }

    internal static IfcRevisionChange CopyChange(EditChange view) => new(view.Revision,
        view.SemanticsChanged != 0, view.GeometryChanged != 0, Native.Copy<ulong>(view.TouchedIds), view.EntityCount, view.SlotHighWater);

    internal static unsafe IfcMutationResult Mutation(uint status, nint result, nint error, CancellationToken token,
        bool helper = false, bool created = false, bool productRemoval = false)
    {
        using var owned = new EditResult(result);
        EditNative.Check(status, error, token);
        var view = owned.View();
        var change = CopyChange(view.Change);
        var mutation = new IfcMutationResult(EditReads.CopyState(view.State), change);
        if (helper)
        {
            EditHelperView details;
            EditNative.CheckView(EditNative.ResultHelperView(result, &details, (uint)sizeof(EditHelperView)));
            var routes = Native.ReadSpan<EditRoute>(details.Routes);
            var copiedRoutes = new IfcProductRoute[routes.Length];
            for (var i = 0; i < copiedRoutes.Length; i++)
                copiedRoutes[i] = new(routes[i].Product, routes[i].PropertySet, routes[i].Property);
            var rows = Native.ReadSpan<EditHelperCreated>(details.Created);
            var copiedRows = new IfcCreatedEntity[rows.Length];
            for (var i = 0; i < rows.Length; i++)
            {
                var row = rows[i];
                var guid = new ReadOnlySpan<byte>(row.Guid, 22);
                copiedRows[i] = new(row.Id, guid[0] == 0 ? "" : Encoding.ASCII.GetString(guid));
            }
            ulong[]? parts = null;
            if (productRemoval && (NativeFeatures & (1UL << 42)) != 0)
            {
                EditNative.CheckView(EditNative.ResultSurvivingPartIds(result, out var ids, out var count));
                parts = Native.Copy<ulong>(new NativeSpan { Pointer = ids, Length = count });
            }
            mutation = mutation with
            {
                PropertySetId = details.PropertySet, Applied = details.Applied != 0, Routes = copiedRoutes,
                SurvivingPartIds = parts,
                RemovedIds = Native.Copy<ulong>(details.Removed), UpdatedIds = Native.Copy<ulong>(details.Updated), Created = copiedRows,
            };
        }
        if (created)
        {
            EditCreatedView details;
            EditNative.CheckView(EditNative.ResultCreatedView(result, &details, (uint)sizeof(EditCreatedView)));
            var ids = details.Bootstrap;
            var placements = (NativeFeatures & (1UL << 38)) != 0 ? EditNative.PlacementIds(result) : 0;
            mutation = mutation with
            {
                CreatedIds = new(details.FirstId, details.RecordCount, details.MapId, Native.Copy<ulong>(details.RowIds),
                    new(ids.Project, ids.Units, ids.ModelContext, ids.BodyContext, ids.AxisContext, ids.Site,
                        ids.Building, ids.Storey, ids.OwnerHistory), details.UpperBound, details.BodyBytes)
                {
                    PlacementIds = placements == 0 ? [] : Native.Copy<ulong>(new NativeSpan { Pointer = placements, Length = details.RowIds.Length }),
                },
            };
        }
        return mutation;
    }

    private static JsonElement OwnedJson(uint status, nint result, nint error, CancellationToken token = default)
    {
        using var owned = new EditResult(result);
        EditNative.Check(status, error, token);
        using var document = EditReads.Json(owned);
        return document.RootElement.Clone();
    }

    private static ulong[] OwnedIntegers(uint status, nint result, nint error, CancellationToken token)
    {
        using var owned = new EditResult(result);
        EditNative.Check(status, error, token);
        return owned.Integers().ToArray();
    }

    private static unsafe NativeSpan Span(void* pointer, int count) => new() { Pointer = (nint)pointer, Length = (ulong)count };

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

}
