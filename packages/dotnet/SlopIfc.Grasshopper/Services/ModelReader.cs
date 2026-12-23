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

    /// <summary>The property table of every product, or of the products among <paramref name="ids"/>.</summary>
    internal IfcPropertyTable ReadProperties(ulong[]? ids, CancellationToken token) => ids is null ? reader.ReadProperties(cancellationToken: token)
        : reader.ReadProperties(ids.Distinct().Where(id => reader.Find(id)?.IsA("IfcProduct") == true).ToArray(), cancellationToken: token);

    /// <summary>Every pair that the relationships of <paramref name="type"/> connect, read in one call.</summary>
    internal IEnumerable<(ulong Relationship, ulong Subject, ulong Target)> Relations(string type, string subjects, string target, CancellationToken token)
    {
        var relationships = reader.QueryType(type).Select(relationship => relationship.ExpressId).ToArray();
        if (relationships.Length == 0) return [];
        var table = reader.ReadColumns(relationships, [subjects, target], token);
        var result = new List<(ulong, ulong, ulong)>();
        for (var i = 0; i < relationships.Length; i++)
        {
            token.ThrowIfCancellationRequested();
            var related = table.Column(1)[i];
            if (related.Kind != IfcTableValueKind.Reference) continue;
            foreach (ref readonly var subject in table.Items(table.Column(0)[i]))
                if (subject.Kind == IfcTableValueKind.Reference) result.Add((relationships[i], subject.ReferenceId, related.ReferenceId));
        }
        return result;
    }

    /// <summary>What the lists in these attributes of each entity refer to.</summary>
    internal IEnumerable<(ulong Owner, ulong Member)> References(ulong[] ids, string[] lists, CancellationToken token)
    {
        var table = reader.ReadColumns(ids, Array.ConvertAll(lists, list => (IfcColumn)list), token);
        var result = new List<(ulong, ulong)>();
        for (var column = 0; column < lists.Length; column++)
            for (var i = 0; i < ids.Length; i++)
                foreach (ref readonly var item in table.Items(table.Column(column)[i]))
                    if (item.Kind == IfcTableValueKind.Reference) result.Add((ids[i], item.ReferenceId));
        return result;
    }
}
