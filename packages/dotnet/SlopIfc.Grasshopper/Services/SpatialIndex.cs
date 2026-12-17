using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

/// <summary>Managed relationship IDs only. Built on a worker under the session lease.</summary>
public sealed record SpatialResolution(ulong? Id, string Source, bool Ambiguous = false);

public sealed class SpatialIndex
{
    private readonly Dictionary<ulong, HashSet<ulong>> containment = [];
    private readonly Dictionary<ulong, HashSet<ulong>> parents = [];
    private readonly Dictionary<ulong, HashSet<ulong>> types = [];
    private readonly HashSet<ulong> storeys;
    private readonly Dictionary<ulong, HashSet<ulong>> containedChildren = [];
    private readonly Dictionary<ulong, HashSet<ulong>> aggregateChildren = [];

    internal SpatialIndex(ModelReader model, ModelSession session, CancellationToken token)
    {
        storeys = model.QueryType("IfcBuildingStorey").Select(e => e.ExpressId).ToHashSet();
        Add("IfcRelContainedInSpatialStructure", "RelatedElements", "RelatingStructure", containment);
        Add("IfcRelAggregates", "RelatedObjects", "RelatingObject", parents);
        Add("IfcRelDefinesByType", "RelatedObjects", "RelatingType", types);
        Invert(containment, containedChildren); Invert(parents, aggregateChildren);
        void Invert(Dictionary<ulong, HashSet<ulong>> source, Dictionary<ulong, HashSet<ulong>> target)
        {
            foreach (var row in source)
            {
                token.ThrowIfCancellationRequested();
                foreach (var parent in row.Value)
                {
                    if (!target.TryGetValue(parent, out var children)) target[parent] = children = [];
                    children.Add(row.Key);
                }
            }
        }
        void Add(string type, string children, string parent, Dictionary<ulong, HashSet<ulong>> destination)
        {
            foreach (var relation in model.QueryType(type))
            {
                token.ThrowIfCancellationRequested();
                var target = session.Attribute(relation, parent);
                if (target?.Kind != IfcValueKind.Reference) continue;
                foreach (var id in session.References(relation, children, token))
                {
                    if (!destination.TryGetValue(id, out var targets)) destination[id] = targets = [];
                    targets.Add(target.ReferenceId); // Repeated identical assignments are harmless.
                }
            }
        }
    }

    public SpatialResolution ResolveStorey(ulong id, CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        if (storeys.Contains(id)) return new(id, "relationship: Storey");
        if (!parents.ContainsKey(id) && containment.TryGetValue(id, out var direct) && direct.Count == 1)
        {
            var target = direct.Single();
            if (storeys.Contains(target)) return new(target, "relationship: Storey");
        }
        var visited = new HashSet<ulong>();
        var candidates = new HashSet<ulong>();
        var ambiguousParents = new HashSet<ulong>();
        var pending = new Stack<ulong>();
        pending.Push(id);
        while (pending.TryPop(out var current))
        {
            token.ThrowIfCancellationRequested();
            if (!visited.Add(current)) continue;
            if (storeys.Contains(current)) { candidates.Add(current); continue; }
            Follow(parents); Follow(containment);
            void Follow(Dictionary<ulong, HashSet<ulong>> relationships)
            {
                if (!relationships.TryGetValue(current, out var targets)) return;
                if (targets.Count > 1) ambiguousParents.UnionWith(targets);
                foreach (var target in targets) pending.Push(target);
            }
        }
        // Even if both parents lead to the same storey, the authored parent is ambiguous.
        var ambiguous = candidates.Count > 1 || ambiguousParents.Count > 0;
        var details = candidates.Count > 1 ? candidates : ambiguousParents;
        return new(!ambiguous && candidates.Count == 1 ? candidates.Single() : null,
            ambiguous ? "ambiguous storey: " + Ids(details) : "relationship: Storey", ambiguous);
    }
    public SpatialResolution ResolveType(ulong id)
    {
        if (!types.TryGetValue(id, out var targets)) return new(null, "relationship: TypeName");
        return targets.Count == 1 ? new(targets.Single(), "relationship: TypeName")
            : new(null, "ambiguous type: " + Ids(targets), true);
    }
    private static string Ids(IEnumerable<ulong> ids) => string.Join(", ", ids.Order().Select(id => "#" + id));
    public ulong? Storey(ulong id, CancellationToken token = default) => ResolveStorey(id, token).Id;
    public ulong? TypeObject(ulong id) => ResolveType(id).Id;
    internal IEnumerable<ulong> SpatialParents(ulong id) =>
        parents.GetValueOrDefault(id, []).Concat(containment.GetValueOrDefault(id, [])).Distinct();
    internal IEnumerable<ulong> DirectChildren(ulong id) =>
        containedChildren.GetValueOrDefault(id, []).Concat(aggregateChildren.GetValueOrDefault(id, [])).Distinct();
    internal IEnumerable<ulong> AggregatedChildren(ulong id) => aggregateChildren.GetValueOrDefault(id, []);
}

public sealed partial class ModelSession
{
    private const int CapturedElementCapacity = 32_768;
    private readonly Dictionary<ulong, ElementReference> capturedElements = [];
    private SpatialIndex? spatialIndex;
    private readonly Dictionary<(uint Type, uint Count, string Name), ulong?> attributeIndices = [];
    public SpatialIndex GetSpatialIndex(CancellationToken token = default) =>
        Read((native, cancellation) => spatialIndex ??= new(native, this, cancellation), token);

    internal ulong? AttributeIndex(IfcEntityRef entity, string name) =>
        AttributeIndex(entity, name.ToUpperInvariant(), entity.TypeId, entity.AttributeCount);

    private ulong? AttributeIndex(IfcEntityRef entity, string name, uint type, uint count)
    {
        if (type == uint.MaxValue) return null; // Extension records have no EXPRESS attribute-name metadata.
        var key = (type, count, name);
        if (attributeIndices.TryGetValue(key, out var cached)) return cached;
        ulong? found = null;
        for (ulong i = 0; i < count; i++)
            if (entity.GetAttributeName(i).Equals(name, StringComparison.OrdinalIgnoreCase)) { found = i; break; }
        // Include the authored count so short records cannot poison schema positions.
        if (name.Length <= 256)
        {
            if (attributeIndices.Count >= 8192) attributeIndices.Clear();
            attributeIndices[key] = found;
        }
        return found;
    }
    internal IfcValue? Attribute(IfcEntityRef entity, string name) => AttributeIndex(entity, name) is { } i ? entity.GetAttribute(i) : null;
    internal IEnumerable<ulong> References(IfcEntityRef entity, string name, CancellationToken token)
    {
        if (AttributeIndex(entity, name) is not { } index) yield break;
        var value = entity.GetAttribute(index);
        if (value.Kind == IfcValueKind.Reference) { yield return value.ReferenceId; yield break; }
        if (value.Kind != IfcValueKind.List) yield break;
        for (ulong i = 0; i < value.ChildCount; i++)
        {
            token.ThrowIfCancellationRequested();
            var child = entity.GetAttribute(index, i);
            if (child.Kind == IfcValueKind.Reference) yield return child.ReferenceId;
        }
    }
    internal string StringAttribute(IfcEntityRef entity, string name) => Attribute(entity, name) is { Kind: IfcValueKind.String } value ? value.Text : string.Empty;
    internal ElementGoo Capture(IfcEntityRef entity)
    {
        System.Diagnostics.Debug.Assert(Monitor.IsEntered(gate));
        // The authored identity is immutable for this session. Only the Goo
        // wrapper is duplicated so callers can replace its Value independently.
        if (!capturedElements.TryGetValue(entity.ExpressId, out var reference))
        {
            var row = reader.DescribeIdentity(entity);
            var type = typeNames.TryGetValue(row.TypeId, out var knownName) ? knownName : row.TypeName ?? entity.TypeName;
            var name = AttributeIndex(entity, "NAME", row.TypeId, row.AttributeCount) is { } i &&
                entity.GetAttribute(i) is { Kind: IfcValueKind.String } value ? value.Text : string.Empty;
            reference = new(this, entity.ExpressId, IfcTypeNames.Display(type), name, row.GlobalId);
            if (capturedElements.Count < CapturedElementCapacity) capturedElements.Add(entity.ExpressId, reference);
        }
        return new ElementGoo { Value = reference };
    }
    public ElementGoo[] Elements(ulong[] ids, CancellationToken token = default) => Read((native, cancellation) =>
    {
        var result = new ElementGoo[ids.Length];
        for (var i = 0; i < ids.Length; i++)
        {
            cancellation.ThrowIfCancellationRequested();
            result[i] = Capture(EntityInputs.Resolve(native, ids[i]));
        }
        return result;
    }, token);

    /// <summary>The elements of <paramref name="ids"/> this model still holds, in order. An Apply
    /// result omits the products its edits deleted (E9).</summary>
    internal ElementGoo[] LiveElements(ulong[] ids, CancellationToken token = default) => Read((native, cancellation) =>
    {
        var result = new List<ElementGoo>(ids.Length);
        foreach (var id in ids)
        {
            cancellation.ThrowIfCancellationRequested();
            if (native.Find(id) is { } entity) result.Add(Capture(entity));
        }
        return result.ToArray();
    }, token);

    /// <summary>The snapshot's entities this model still holds, or null (all of them) when its
    /// chain deletes nothing. An Apply result shows the opened file's geometry, so Geometry omits
    /// the products its edits deleted, with whatever the product helper removed alongside (E9).</summary>
    internal ulong[]? GeometryEntities(GeometrySnapshot snapshot, CancellationToken token)
    {
        if (Chain is not { } chain || !chain.Layers.Any(layer => layer.Edits.Any(edit => edit.Operation == IfcEditOperation.DeleteElement))) return null;
        return Read((native, cancellation) =>
        {
            var live = new List<ulong>(snapshot.EntityExpressIds.Length);
            foreach (var id in snapshot.EntityExpressIds)
            {
                cancellation.ThrowIfCancellationRequested();
                if (native.Find(id) is not null) live.Add(id);
            }
            return live.ToArray();
        }, token);
    }

    internal (ElementGoo[] Elements, BakeMetadata[] Metadata) CaptureStaleGeometry(ulong[] ids, CancellationToken token) =>
        Read((native, cancellation) =>
        {
            var elements = new ElementGoo[ids.Length];
            var metadata = new BakeMetadata[ids.Length];
            var visible = new List<int>();
            for (var i = 0; i < ids.Length; i++)
            {
                cancellation.ThrowIfCancellationRequested();
                if (native.Find(ids[i]) is { } entity)
                {
                    elements[i] = Capture(entity);
                    visible.Add(i);
                }
                else
                {
                    // The retained snapshot was prepared from opening content.
                    // A deleted element still needs an aligned label for its meshes.
                    elements[i] = Capture(EntityInputs.Resolve(source.Reader, ids[i]));
                    var reference = elements[i].Value;
                    metadata[i] = new(reference, reference.GlobalId ?? "", "", null, reference.Name, "", [],
                        new Dictionary<string, string>());
                }
            }
            var current = BakeAttributes.Capture(visible.Select(i => elements[i].Value).ToArray(), cancellation);
            for (var i = 0; i < visible.Count; i++) metadata[visible[i]] = current[i];
            return (elements, metadata);
        }, token);

    internal IReadOnlyDictionary<string, int> AttributeCoverage(ulong[] ids, CancellationToken token) => Read((native, cancellation) =>
    {
        var counts = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        var names = new Dictionary<(uint Type, uint Count), string[]>();
        foreach (var id in ids)
        {
            cancellation.ThrowIfCancellationRequested();
            var entity = EntityInputs.Resolve(native, id);
            var type = entity.TypeId;
            if (type == uint.MaxValue) continue;
            var count = entity.AttributeCount;
            if (!names.TryGetValue((type, count), out var attributes))
                names[(type, count)] = attributes = Enumerable.Range(0, checked((int)count)).Select(i => entity.GetAttributeName((ulong)i)).ToArray();
            for (var i = 0; i < attributes.Length; i++)
                if (attributes[i].Length != 0 && entity.GetAttribute((ulong)i).Kind is not (IfcValueKind.Omitted or IfcValueKind.Derived))
                    counts[attributes[i]] = counts.GetValueOrDefault(attributes[i]) + 1;
        }
        return counts;
    }, token);
}
