using System.Text.Json;

namespace SlopIfc;

/// <summary>Identity of the model owner and the committed revision used for rendering.</summary>
public readonly record struct IfcGeometryRevision(ulong OwnerGeneration, ulong Revision);

internal readonly record struct GeometryProvenance(IfcGeometryRevision Rendered, IfcEditModel? LiveOwner = null)
{
    internal GeometrySnapshot Stamp(GeometrySnapshot snapshot)
    {
        ulong? current = Rendered.Revision;
        if (LiveOwner is not null)
        {
            try { current = LiveOwner.GetRevision(); }
            catch (ObjectDisposedException) { current = null; }
        }
        return snapshot with
        {
            OwnerGeneration = Rendered.OwnerGeneration,
            RenderedRevision = Rendered.Revision,
            ContentRevision = current,
            IsStale = current != Rendered.Revision,
        };
    }
}

/// <summary>The common read surface of an eager <see cref="IfcModel"/> and an edited model
/// (M5 bindings, "Common reader and eager attachment"). Entity references, metadata,
/// semantic results and prepared geometry are owned by the caller and outlive the reader
/// where the concrete type says so.</summary>
public interface IIfcReader : IDisposable
{
    string Schema { get; }
    IfcGeometryRevision GeometryRevision => default;
    ulong Count { get; }
    IReadOnlyList<IfcTypeSummary> GetTypeCounts(CancellationToken cancellationToken = default, Action<ulong, ulong>? progress = null);
    IfcEntityRef EntityAt(ulong index);
    IfcEntityRef? Find(ulong expressId);
    IfcEntityRef? FindByGuid(string guid);
    IReadOnlyList<IfcEntityRef> QueryType(string typeName, bool includeSubtypes = true);
    IfcMetadata ProjectMetadata(ReadOnlySpan<ulong> expressIds, CancellationToken cancellationToken = default);
    /// <summary>The property and quantity sets of every IfcProduct, in file order.</summary>
    IfcPropertyTable ReadProperties(bool includeType = true, CancellationToken cancellationToken = default);
    /// <summary>The property and quantity sets of the given entities, in the given order.</summary>
    IfcPropertyTable ReadProperties(ReadOnlySpan<ulong> expressIds, bool includeType = true, CancellationToken cancellationToken = default);
    /// <summary>Attributes of many entities in one call.</summary>
    IfcColumnTable ReadColumns(ReadOnlySpan<ulong> expressIds, ReadOnlySpan<IfcColumn> columns, CancellationToken cancellationToken = default);
    /// <summary>The authored properties, quantities, materials and project units of the selected products as records, decoded from semantic binary format 1.
    /// Readers outside this library that do not implement it throw <see cref="NotSupportedException"/>.</summary>
    IfcSemanticBatch QuerySemanticBatch(ReadOnlySpan<ulong> expressIds, bool includeType = true, CancellationToken cancellationToken = default) =>
        throw new NotSupportedException($"{GetType().Name} does not read semantic binary batches.");
    JsonElement QueryAnalytic(ReadOnlySpan<ulong> expressIds, AnalyticKinds kinds = AnalyticKinds.All, CancellationToken cancellationToken = default);
    JsonElement GetGeoreferencing();
    IfcPreparedGeometry PrepareGeometry(GeometryOptions? options = null, CancellationToken cancellationToken = default);
    IfcGeometryBatches PrepareGeometryBatches(GeometryOptions? options = null, GeometryBatchOptions? batches = null, CancellationToken cancellationToken = default);
    JsonElement Validate(uint maxDiagnostics = 1000, ulong? workBudget = null, CancellationToken cancellationToken = default);
}
