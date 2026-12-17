namespace SlopIfc.Grasshopper.Services;

/// <summary>The data reader for a Grasshopper model session.</summary>
public sealed class ModelReader
{
    private readonly IIfcReader reader;
    private readonly IfcModel? source;

    internal ModelReader(IIfcReader reader, IfcModel? source = null)
    {
        this.reader = reader;
        this.source = source;
    }

    public string Schema => reader.Schema;
    public ulong Count => reader.Count;
    public IReadOnlyList<IfcTypeSummary> GetTypeCounts(CancellationToken token = default, Action<ulong, ulong>? progress = null)
    {
        var counts = reader.GetTypeCounts(token, progress);
        if (source is null) return counts;

        // The edit store uses schema spellings. Preserve the eager reader's spelling for
        // existing types while keeping the overlay's counts and any newly introduced types.
        var sourceNames = source.GetTypeCounts(token).Where(type => type.TypeId != uint.MaxValue)
            .ToDictionary(type => type.TypeId, type => type.Type);
        return Array.AsReadOnly(counts.Select(type => type with { Type = sourceNames.GetValueOrDefault(type.TypeId, type.Type) })
            .OrderBy(type => type.Type, StringComparer.Ordinal).ToArray());
    }
    public IfcEntityRef? Find(ulong id) => reader.Find(id);
    public IfcEntityRef? FindByGuid(string guid) => reader.FindByGuid(guid);
    public IReadOnlyList<IfcEntityRef> QueryType(string type, bool includeSubtypes = true) => reader.QueryType(type, includeSubtypes);
    public IfcMetadata ProjectMetadata(ReadOnlySpan<ulong> ids) => reader.ProjectMetadata(ids);

    internal (uint TypeId, uint AttributeCount, string? TypeName, string? GlobalId) DescribeIdentity(IfcEntityRef entity) =>
        reader is IfcModel eager ? eager.DescribeIdentity(entity.ExpressId) :
        (entity.TypeId, entity.AttributeCount, null, entity.GlobalId);

    internal IfcSemanticBatch QuerySemanticBatch(ReadOnlySpan<ulong> ids, bool includeType, CancellationToken token) =>
        reader.QuerySemanticBatch(ids, includeType, token);
}
