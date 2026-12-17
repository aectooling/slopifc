using System.Globalization;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

public sealed record PropertyRow
{
    public string Set { get; }
    public string Key { get; }
    public IGH_Goo? Value { get; init; }
    public string Unit { get; }
    public string Source { get; }
    public string QualifiedKey { get; }
    public PropertyRow(string set, string key, IGH_Goo? value, string unit, string source)
    { Set = set; Key = key; Value = value; Unit = unit; Source = source; QualifiedKey = set + "." + key; }
}
public sealed record ElementSemantics(PropertyRow[] Rows, string Status);
public sealed record ResolvedValue(IGH_Goo? Value, string Unit, bool Found, string Source, bool Conflict = false, bool Problem = false);

public sealed partial class ModelSession
{
    private const int SemanticBatchSize = 128;
    // Conservative retained-size estimate including dictionary/LRU nodes, rows, Goo and UTF-16 strings.
    // No element-count cap: a 16k-element working set must survive subsequent keys/components.
    private const int MaxCacheBytes = 192 * 1024 * 1024;
    private const int EditedCacheBytes = 32 * 1024 * 1024;
    private readonly PropertyCache properties;
    private long semanticResolveTicks;

    /// <summary>Caller-owned rows and Goo. Weighted LRUs retain up to an estimated 192 MiB for
    /// the shared base and 32 MiB for a changed overlay. Request and output storage are separate.
    /// The cache synchronizes itself, so on an immutable model this never waits for geometry.</summary>
    public IReadOnlyDictionary<ulong, ElementSemantics> QuerySemantics(ulong[] ids, bool includeType = true, CancellationToken token = default,
        Action<string>? report = null) => ReadShared((_, cancellation) =>
        properties.Query(ids, includeType, cancellation, report).ToDictionary(p => p.Key, p => Copy(p.Value)), token);

    /// <summary>A weighted LRU of parsed rows. An Apply result's cache keeps rows only for the
    /// products its edits affected (and non-products, which affectedProducts does not list) and
    /// reads every other product through to the opened model's cache.
    /// <para>Thread-safe on its own: <c>gate</c> guards the LRU and the product lookups and is never
    /// held across a native read, and the readers serialize their own native calls. Concurrent misses
    /// of one key may both read it; <see cref="Store"/> keeps the first.</para></summary>
    private sealed class PropertyCache(ModelReader reader, int capacity, PropertyCache? fallback = null, IReadOnlySet<ulong>? affected = null)
    {
        private sealed record CachedSemantics(ElementSemantics Data, int Bytes, LinkedListNode<(ulong Id, bool Type)> Node);
        private readonly object gate = new();
        private readonly Dictionary<(ulong Id, bool Type), CachedSemantics> semanticCache = [];
        private readonly LinkedList<(ulong Id, bool Type)> semanticOrder = [];
        private int semanticBytes;
        private long semanticParseTicks, semanticCacheHits, semanticCacheMisses;

        // IsA(IfcProduct) answers for the override split. Bounded and counted inside the Apply result's
        // 32 MiB: ModelSession gives the row cache EditedCacheBytes minus ProductLookupBytes.
        private readonly Dictionary<ulong, bool> products = [];
        internal const int ProductLookupEntries = 65_536;
        internal const int ProductLookupBytes = ProductLookupEntries * 32;

        // Internal callers read the rows in place. Public outputs copy Goo.
        internal IReadOnlyDictionary<ulong, ElementSemantics> Query(ulong[] ids, bool includeType,
            CancellationToken cancellation, Action<string>? report)
        {
            if (fallback is null) return QueryOwn(ids, includeType, cancellation, report);
            var inherited = new List<ulong>();
            var own = new List<ulong>();
            foreach (var id in ids.Distinct())
            {
                cancellation.ThrowIfCancellationRequested();
                (!affected!.Contains(id) && IsProduct(id) ? inherited : own).Add(id);
            }
            var result = new Dictionary<ulong, ElementSemantics>(fallback.Query([.. inherited], includeType, cancellation, report));
            foreach (var row in QueryOwn([.. own], includeType, cancellation, report)) result[row.Key] = row.Value;
            return result;
        }

        private bool IsProduct(ulong id)
        {
            lock (gate) if (products.TryGetValue(id, out var known)) return known;
            var product = reader.Find(id)?.IsA("IfcProduct") == true;
            lock (gate)
            {
                if (products.Count >= ProductLookupEntries) products.Clear();
                products[id] = product;
            }
            return product;
        }

        private IReadOnlyDictionary<ulong, ElementSemantics> QueryOwn(ulong[] ids, bool includeType,
            CancellationToken cancellation, Action<string>? report)
        {
            var result = new Dictionary<ulong, ElementSemantics>();
            var missing = new List<ulong>();
            lock (gate)
            {
                foreach (var id in ids.Distinct())
                {
                    cancellation.ThrowIfCancellationRequested();
                    if (TryGet((id, includeType), out var data))
                    {
                        semanticCacheHits++;
                        result[id] = data;
                    }
                    else { missing.Add(id); semanticCacheMisses++; }
                }
            }
            var queried = 0;
            foreach (var idsInBatch in missing.Chunk(SemanticBatchSize))
            {
                cancellation.ThrowIfCancellationRequested();
                var batch = reader.QuerySemanticBatch(idsInBatch, includeType, cancellation);
                var timer = System.Diagnostics.Stopwatch.GetTimestamp();
                var projectUnits = new Dictionary<string, Dictionary<string, List<string>>>();
                for (var p = 0; p < batch.ProductCount; p++)
                {
                    cancellation.ThrowIfCancellationRequested();
                    var product = batch.Product(p);
                    var parsed = ParseSemantics(batch, product, projectUnits, cancellation);
                    result[product.ExpressId] = Store((product.ExpressId, includeType), parsed);
                }
                Interlocked.Add(ref semanticParseTicks, System.Diagnostics.Stopwatch.GetTimestamp() - timer);
                queried += idsInBatch.Length;
                report?.Invoke($"Reading properties {queried}/{missing.Count}");
            }
            return result;
        }

        private bool TryGet((ulong Id, bool Type) key, out ElementSemantics data)
        {
            data = null!;
            if (!semanticCache.TryGetValue(key, out var cached)) return false;
            semanticOrder.Remove(cached.Node);
            semanticOrder.AddLast(cached.Node);
            data = cached.Data;
            return true;
        }

        private ElementSemantics Store((ulong Id, bool Type) key, ElementSemantics parsed)
        {
            var bytes = 256 + parsed.Rows.Sum(r => 256L + 2L * (r.Set.Length + r.Key.Length + r.QualifiedKey.Length +
                r.Unit.Length + r.Source.Length + (r.Value?.ToString()?.Length ?? 0)));
            if (bytes > capacity) return parsed;
            lock (gate)
            {
                // A sibling can fill the same miss while this batch is being read and parsed.
                if (TryGet(key, out var cached)) return cached;
                while (semanticBytes + bytes > capacity)
                {
                    var evicted = semanticOrder.First!.Value;
                    semanticOrder.RemoveFirst();
                    semanticBytes -= semanticCache[evicted].Bytes;
                    semanticCache.Remove(evicted);
                }
                var node = semanticOrder.AddLast(key);
                semanticCache.Add(key, new(parsed, (int)bytes, node));
                semanticBytes += (int)bytes;
                return parsed;
            }
        }

        internal void Clear()
        {
            lock (gate)
            {
                semanticCache.Clear();
                semanticOrder.Clear();
                semanticBytes = 0;
                products.Clear();
            }
        }
    }

    internal IReadOnlyDictionary<string, int> PropertyCoverage(ulong[] ids, bool includeType, CancellationToken token) => ReadShared((_, cancellation) =>
    {
        var semantics = properties.Query(ids, includeType, cancellation, null);
        var counts = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        foreach (var id in ids)
        {
            cancellation.ThrowIfCancellationRequested();
            foreach (var key in semantics[id].Rows.Select(r => r.QualifiedKey).Distinct(StringComparer.OrdinalIgnoreCase))
                counts[key] = counts.GetValueOrDefault(key) + 1;
        }
        return counts;
    }, token);

    private static ElementSemantics Copy(ElementSemantics data) => new(data.Rows.Select(r => r with { Value = r.Value?.Duplicate() }).ToArray(), data.Status);

    internal static ElementSemantics ParseSemantics(IfcSemanticBatch batch, IfcSemanticProduct product, Dictionary<string, Dictionary<string, List<string>>> projectUnits, CancellationToken token)
    {
        var projectStatus = product.ProjectStatus;
        var projectId = product.ProjectId?.ToString(CultureInfo.InvariantCulture) ?? "";
        var completeProject = projectStatus == "complete";
        var unitsKey = completeProject ? projectId : "";
        var knownUnits = projectUnits.TryGetValue(unitsKey, out var units);
        if (!knownUnits) projectUnits[unitsKey] = units = new(StringComparer.OrdinalIgnoreCase);
        if (!knownUnits && completeProject)
            for (var i = 0; i < batch.ProjectUnitCount; i++)
                if (batch.ProjectUnits(i) is var context && context.ProjectId == product.ProjectId)
                    ReadUnits(context.Assignment);
        void ReadUnits(IfcSemanticNode node)
        {
            token.ThrowIfCancellationRequested();
            if (node.Status != "complete") return;
            var dimension = UnitFormatting.AttributeText(node, "UnitType").Trim('.');
            if (dimension.Length > 0)
            {
                if (!units!.TryGetValue(dimension, out var candidates)) units[dimension] = candidates = [];
                candidates.Add(UnitFormatting.Format(node));
                return; // Nested conversion/derived unit definitions are not additional project units.
            }
            for (var i = 0; i < node.ChildCount; i++) ReadUnits(node.Child(i));
        }

        var rows = new List<PropertyRow>();
        for (var a = 0; a < product.AssignmentCount; a++)
        {
            token.ThrowIfCancellationRequested();
            var assignment = product.Assignment(a);
            var definition = assignment.Definition;
            var material = assignment.Kind == "material";
            var set = UnitFormatting.AttributeText(definition, "Name");
            if (set.Length == 0) set = definition.TypeName + " #" + definition.ExpressId.ToString(CultureInfo.InvariantCulture);
            var source = $"{assignment.Origin}; owner #{assignment.OwnerId.ToString(CultureInfo.InvariantCulture)}";
            if (assignment.RelationshipId is { } relationship) source += "; relationship #" + relationship.ToString(CultureInfo.InvariantCulture);
            if (assignment.TypeRelationshipId is { } typeRelationship) source += "; type relationship #" + typeRelationship.ToString(CultureInfo.InvariantCulture);
            Walk(definition, material ? "Material" : set, "", source, material, 0);
        }

        void Walk(IfcSemanticNode node, string set, string parent, string source, bool material, int depth)
        {
            token.ThrowIfCancellationRequested();
            if (depth > 32) return; // Native semantic extraction reports its own depth-limit status.
            var name = UnitFormatting.AttributeText(node, "Name");
            var type = node.TypeName;
            var nodeStatus = node.Status;
            var nodeSource = source + (nodeStatus == "complete" ? "" : "; extraction: " + nodeStatus);
            var isSet = type.Equals("IfcPropertySet", StringComparison.OrdinalIgnoreCase) || type.Equals("IfcElementQuantity", StringComparison.OrdinalIgnoreCase);
            var expressId = node.ExpressId.ToString(CultureInfo.InvariantCulture);
            var key = isSet ? parent : parent + (parent.Length == 0 ? "" : ".") + (name.Length > 0 ? name : type + " #" + expressId);
            var explicitUnits = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            var expanded = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            for (var i = 0; i < node.ChildCount; i++)
            {
                var attr = node.ChildAttribute(i); expanded.Add(attr);
                if (attr is "Unit" or "DefiningUnit" or "DefinedUnit") explicitUnits[attr] = UnitFormatting.Format(node.Child(i));
                if (attr == "EnumerationReference")
                {
                    var enumeration = node.Child(i);
                    for (var j = 0; j < enumeration.ChildCount; j++)
                        if (enumeration.ChildAttribute(j) == "Unit") explicitUnits["Unit"] = UnitFormatting.Format(enumeration.Child(j));
                }
            }
            var values = new List<int>();
            for (var i = 0; i < node.AttributeCount; i++)
            {
                var attr = node.AttributeName(i);
                if (!expanded.Contains(attr) && (attr == "NominalValue" || attr.EndsWith("Value", StringComparison.Ordinal) || attr.EndsWith("Values", StringComparison.Ordinal)))
                    values.Add(i);
            }
            foreach (var index in values)
            {
                var attr = node.AttributeName(index);
                var raw = node.AttributeValue(index);
                var value = TypedValues.FromValue(raw);
                var unitKey = attr == "DefiningValues" ? "DefiningUnit" : attr == "DefinedValues" ? "DefinedUnit" : "Unit";
                var unit = explicitUnits.GetValueOrDefault(unitKey, "");
                var note = unit.Length == 0 ? "no explicit unit" : "explicit unit";
                if (unit.Length == 0)
                {
                    var dimension = UnitFormatting.ValueUnit(raw, attr, type);
                    if (units!.TryGetValue(dimension, out var candidates) && candidates.Count == 1)
                    { unit = candidates[0]; note = "resolved from project #" + projectId; }
                    else if (dimension.Length > 0) note = "project unit unresolved (" + projectStatus + "; no unique compatible definition)";
                }
                if (value is null && raw is { } authored && TypedValues.MentionsUnknown(authored)) note += "; UNKNOWN → null";
                if (raw?.Kind == IfcSemanticValueKind.List) note += "; aggregate summary (up to 32 items)";
                rows.Add(new(set, key + (values.Count > 1 ? "." + attr : ""), value, unit, nodeSource + "; " + note));
            }
            if (material && type.Equals("IfcMaterial", StringComparison.OrdinalIgnoreCase))
                rows.Add(new("Material", name.Length > 0 ? name : "#" + expressId, new GH_String(name), "", nodeSource));
            for (var i = 0; i < node.ChildCount; i++)
            {
                var attr = node.ChildAttribute(i);
                if (attr is "Unit" or "DefiningUnit" or "DefinedUnit" or "EnumerationReference") continue;
                Walk(node.Child(i), set, key, source, material, depth + 1);
            }
            if (values.Count == 0 && node.ChildCount == 0 && !material && nodeStatus != "complete")
                rows.Add(new(set, key, null, "", nodeSource));
        }
        return new(rows.ToArray(), product.Status + "; project: " + projectStatus);
    }

    public ResolvedValue[] ResolveValues(ulong[] ids, string key, bool includeType = true, CancellationToken token = default) =>
        ResolveKeys(ids, [key], includeType, token)[0];

    public ResolvedValue[][] ResolveKeys(ulong[] ids, string[] keys, bool includeType = true, CancellationToken token = default,
        Action<string>? report = null, IReadOnlyDictionary<ulong, ElementSemantics>? semanticData = null)
    {
        // A qualified key or Material always reads semantics. Read them first under the lease alone
        // on immutable sessions, so a long semantic query never holds the session's cache lock
        // while live edit sessions keep a single-revision Read.
        if (live is null && semanticData is null && keys.Any(key => key.Trim() is var k && (k.Contains('.') || k.Equals("Material", StringComparison.OrdinalIgnoreCase))))
            semanticData = ReadShared((_, cancellation) => properties.Query(ids, includeType, cancellation, report), token);
        return ResolveKeysLocked(ids, keys, includeType, token, report, semanticData);
    }

    private ResolvedValue[][] ResolveKeysLocked(ulong[] ids, string[] keys, bool includeType, CancellationToken token,
        Action<string>? report, IReadOnlyDictionary<ulong, ElementSemantics>? semanticData) => Read((native, cancellation) =>
    {
        // Only query semantics when a property or material is requested. Direct metadata stays inexpensive.
        IReadOnlyDictionary<ulong, ElementSemantics>? semantics = semanticData;
        var result = new ResolvedValue[keys.Length][];
        for (var k = 0; k < keys.Length; k++)
        {
            result[k] = new ResolvedValue[ids.Length];
            var key = keys[k].Trim();
            if (key.Length == 0) throw new ArgumentException("Choose or wire at least one nonempty property key.");
            for (var i = 0; i < ids.Length; i++)
            {
                cancellation.ThrowIfCancellationRequested();
                var entity = EntityInputs.Resolve(native, ids[i]);
                if (key.Equals("Type", StringComparison.OrdinalIgnoreCase)) result[k][i] = new(new GH_String(IfcTypeNames.Display(entity.TypeName)), "", true, "attribute: IFC type");
                else if (key.Equals("Storey", StringComparison.OrdinalIgnoreCase) || key.Equals("TypeName", StringComparison.OrdinalIgnoreCase))
                {
                    var index = GetSpatialIndex(cancellation);
                    var target = key.Equals("Storey", StringComparison.OrdinalIgnoreCase) ? index.ResolveStorey(ids[i], cancellation) : index.ResolveType(ids[i]);
                    var goo = target.Id is { } id ? Capture(EntityInputs.Resolve(native, id)) : null;
                    var isStorey = key.Equals("Storey", StringComparison.OrdinalIgnoreCase);
                    IGH_Goo? value = isStorey ? goo : goo is null || goo.Value.Name.Length == 0 ? null : new GH_String(goo.Value.Name);
                    result[k][i] = new(value, "", value is not null, target.Source, Problem: target.Ambiguous);
                }
                else if (!key.Contains('.') && !key.Equals("Material", StringComparison.OrdinalIgnoreCase) && AttributeIndex(entity, key) is { } attribute)
                {
                    var value = ReadValue(native, entity, [attribute], cancellation);
                    result[k][i] = new(value, "", value is not null, "attribute: " + key);
                }
                else if (key.Equals("Name", StringComparison.OrdinalIgnoreCase) || key.Equals("Description", StringComparison.OrdinalIgnoreCase)
                    || key.Equals("GlobalId", StringComparison.OrdinalIgnoreCase) || key.Equals("ObjectType", StringComparison.OrdinalIgnoreCase)
                    || key.Equals("Tag", StringComparison.OrdinalIgnoreCase) || key.Equals("PredefinedType", StringComparison.OrdinalIgnoreCase))
                    result[k][i] = new(null, "", false, "missing attribute: " + key);
                else
                {
                    semantics ??= properties.Query(ids, includeType, cancellation, report);
                    var timer = System.Diagnostics.Stopwatch.GetTimestamp();
                    var resolved = ResolveProperty(semantics[ids[i]], key);
                    result[k][i] = resolved with { Value = resolved.Value?.Duplicate() };
                    semanticResolveTicks += System.Diagnostics.Stopwatch.GetTimestamp() - timer;
                }
            }
        }
        return result;
    }, token);

    private static ResolvedValue ResolveProperty(ElementSemantics data, string key)
    {
        var material = key.Equals("Material", StringComparison.OrdinalIgnoreCase);
        var qualified = key.Contains('.');
        PropertyRow? firstMatch = null;
        List<PropertyRow>? multiple = null;
        foreach (var row in data.Rows)
        {
            var matchesKey = material ? row.Set == "Material" :
                (qualified ? row.QualifiedKey : row.Key).Equals(key, StringComparison.OrdinalIgnoreCase);
            if (!matchesKey) continue;
            if (firstMatch is null) firstMatch = row;
            else (multiple ??= [firstMatch]).Add(row);
        }
        if (firstMatch is null) return new(null, "", false, "missing; extraction: " + data.Status);
        if (multiple is null && !material) return new(firstMatch.Value, firstMatch.Unit, true, firstMatch.Source);
        var matches = multiple?.ToArray() ?? [firstMatch];
        var candidates = matches.Select(r => r.QualifiedKey).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        if (!material && candidates.Length > 1) throw new ArgumentException($"Ambiguous key '{key}': {string.Join(", ", candidates)}. Use a qualified key.");
        var occurrence = matches.Where(r => r.Source.StartsWith("occurrence;", StringComparison.Ordinal)).ToArray();
        var selected = occurrence.Length > 0 ? occurrence : matches;
        if (material)
        {
            var names = string.Join("; ", selected.Select(r => r.Value?.ToString()).Distinct());
            var conflict = occurrence.Length > 0 && matches.Except(occurrence).Any(t => !selected.Any(o => TypedValues.Same(o.Value, t.Value)));
            return new(new GH_String(names), "", true, string.Join(" | ", selected.Select(r => r.Source).Distinct()) + (conflict ? "; conflict with type material" : ""), conflict);
        }
        var first = selected[0];
        if (selected.Skip(1).Any(r => !TypedValues.Same(first.Value, r.Value) || first.Unit != r.Unit))
            return new(null, "", true, $"Conflicting assignments for '{key}': {string.Join(" | ", selected.Select(r => (r.Value?.ToString() ?? "null") + " " + r.Unit + " (" + r.Source + ")"))}", Problem: true);
        var differs = occurrence.Length > 0 && matches.Except(occurrence).Any(r => !TypedValues.Same(first.Value, r.Value) || first.Unit != r.Unit);
        return new(first.Value, first.Unit, true, first.Source + (differs ? "; conflict with type: " + string.Join(" | ", matches.Except(occurrence).Select(r => (r.Value?.ToString() ?? "null") + " " + r.Unit + " (" + r.Source + ")")) : ""), differs);
    }

    internal IGH_Goo? ReadValue(ModelReader native, IfcEntityRef entity, ulong[] path, CancellationToken token, int depth = 0)
    {
        token.ThrowIfCancellationRequested();
        var value = entity.GetAttribute(path);
        return value.Kind switch
        {
            IfcValueKind.Integer => TypedValues.Integer(value.Integer),
            IfcValueKind.Real => new GH_Number(value.Real),
            IfcValueKind.String => new GH_String(value.Text),
            IfcValueKind.Enumeration => TypedValues.Logical(value.Text),
            IfcValueKind.Reference => Capture(EntityInputs.Resolve(native, value.ReferenceId)),
            IfcValueKind.Omitted or IfcValueKind.Derived => null,
            IfcValueKind.TypedWrapper when value.ChildCount == 1 && depth < 32 => ReadValue(native, entity, [..path, 0], token, depth + 1),
            _ => new GH_String(value.Text.Length > 0 ? value.Text : $"{value.Kind} ({value.ChildCount} items)"),
        };
    }

    private void ClearDataCaches()
    {
        spatialIndex = null;
        capturedElements.Clear();
        duplicateGlobalIds = null;
        defaultSelection = null;
        attributeIndices.Clear();
        if (!ReferenceEquals(properties, source.Properties)) properties.Clear();
    }
}
