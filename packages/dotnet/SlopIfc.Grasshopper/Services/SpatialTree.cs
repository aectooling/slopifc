using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

public sealed record SpatialNode(ElementGoo Element, int[] Branch, string Path, double? Elevation, ElementGoo[] Contained);
public sealed record SpatialTreeResult(SpatialNode[] Nodes, string[] Warnings);

public sealed partial class ModelSession
{
    public SpatialTreeResult SpatialTree(bool includeSpaces, double metresToDocumentUnits, CancellationToken token = default) => Read((native, cancellation) =>
    {
        if (!double.IsFinite(metresToDocumentUnits) || metresToDocumentUnits <= 0) throw new ArgumentException("Invalid document length units.");
        var warnings = new HashSet<string>();
        var index = GetSpatialIndex(cancellation);
        var entities = new Dictionary<ulong, IfcEntityRef>();
        foreach (var kind in new[] { "IfcProject", "IfcSite", "IfcBuilding", "IfcBuildingStorey", "IfcSpace" })
            foreach (var entity in native.QueryType(kind)) { cancellation.ThrowIfCancellationRequested(); entities.TryAdd(entity.ExpressId, entity); }
        var allSpatial = entities.Keys.ToHashSet();
        if (!includeSpaces) foreach (var id in entities.Where(p => p.Value.IsA("IfcSpace")).Select(p => p.Key).ToArray()) entities.Remove(id);
        var captured = entities.ToDictionary(p => p.Key, p => Capture(p.Value));
        var children = new Dictionary<ulong, List<ulong>>();
        var roots = new List<ulong>();
        foreach (var id in entities.Keys.Order())
        {
            cancellation.ThrowIfCancellationRequested();
            var parents = index.SpatialParents(id).Where(entities.ContainsKey).Order().ToArray();
            if (parents.Length != 1)
            {
                roots.Add(id);
                if (parents.Length > 1) warnings.Add($"Spatial node #{id} has ambiguous parents; shown as a root.");
                else if (!entities[id].IsA("IfcProject")) warnings.Add($"Spatial node #{id} has no visible parent; shown as a root.");
            }
            else
            {
                if (!children.TryGetValue(parents[0], out var list)) children[parents[0]] = list = [];
                list.Add(id);
            }
        }
        int Compare(ulong a, ulong b)
        {
            var order = NaturalTextComparer.Instance.Compare(captured[a].Value.Name, captured[b].Value.Name);
            return order == 0 ? a.CompareTo(b) : order;
        }
        roots.Sort(Compare); foreach (var list in children.Values) list.Sort(Compare);
        var scale = LengthScale(native, cancellation, warnings) * metresToDocumentUnits;
        var result = new List<SpatialNode>(); var visited = new HashSet<ulong>();
        var pending = new Stack<(ulong Id, int[] Branch, string Parent)>();
        void Visit(ulong root, int ordinal)
        {
            pending.Push((root, [ordinal], ""));
            while (pending.TryPop(out var item))
            {
                cancellation.ThrowIfCancellationRequested();
                if (!visited.Add(item.Id)) { warnings.Add($"Spatial hierarchy cycle at #{item.Id}; duplicate traversal omitted."); continue; }
                var element = captured[item.Id];
                var name = element.Value.Name.Length > 0 ? element.Value.Name : element.Value.ConcreteType + " #" + item.Id;
                var path = item.Parent.Length > 0 ? item.Parent + "/" + name : name;
                double? elevation = null;
                if (entities[item.Id].IsA("IfcBuildingStorey"))
                {
                    var raw = Attribute(entities[item.Id], "Elevation");
                    var number = raw?.Kind == IfcValueKind.Real ? raw.Real : raw?.Kind == IfcValueKind.Integer ? (double?)raw.Integer : null;
                    if (number is { } value && scale is { } multiplier && double.IsFinite(value * multiplier)) elevation = value * multiplier;
                    else if (number is not null) warnings.Add($"Storey #{item.Id}: elevation units could not be resolved; emitted null.");
                }
                var contained = new SortedDictionary<ulong, ElementGoo>();
                var seen = new HashSet<ulong>(); var work = new Stack<ulong>(index.DirectChildren(item.Id));
                while (work.TryPop(out var id))
                {
                    cancellation.ThrowIfCancellationRequested();
                    if (!seen.Add(id)) continue;
                    if (allSpatial.Contains(id))
                    {
                        // Hidden spaces are transparent. Stop at visible spatial nodes so
                        // their contents belong only to the nearest visible ancestor.
                        if (!entities.ContainsKey(id))
                            foreach (var child in index.DirectChildren(id)) work.Push(child);
                        continue;
                    }
                    if (native.Find(id) is not { } entity) { warnings.Add($"Spatial node #{item.Id} references missing element #{id}."); continue; }
                    contained[id] = Capture(entity);
                    foreach (var child in index.AggregatedChildren(id)) work.Push(child);
                }
                result.Add(new(element, item.Branch, path, elevation, contained.Values.ToArray()));
                if (children.TryGetValue(item.Id, out var descendants))
                    for (var i = descendants.Count - 1; i >= 0; i--) pending.Push((descendants[i], [..item.Branch, i], path));
            }
        }
        for (var i = 0; i < roots.Count; i++) Visit(roots[i], i);
        foreach (var id in entities.Keys.Order())
            if (!visited.Contains(id)) { warnings.Add($"Disconnected spatial cycle at #{id}; shown as a root."); Visit(id, roots.Count + result.Count); }
        return new SpatialTreeResult(result.ToArray(), warnings.ToArray());
    }, token);

    // Mirrors the geometry resolver's project-assignment precedence, SI prefixes and
    // nested conversion factors, without preparing any geometry. Unusable units stay null.
    private double? LengthScale(ModelReader native, CancellationToken token, HashSet<string> warnings)
    {
        var projects = native.QueryType("IfcProject");
        var assignments = projects.SelectMany(p => References(p, "UnitsInContext", token)).Distinct().ToArray();
        if (assignments.Length == 0) assignments = native.QueryType("IfcUnitAssignment").Select(e => e.ExpressId).ToArray();
        var scales = new List<double>();
        foreach (var assignment in assignments)
        {
            token.ThrowIfCancellationRequested();
            if (native.Find(assignment) is not { } a) { warnings.Add("Missing project unit assignment."); return null; }
            foreach (var id in References(a, "Units", token))
            {
                if (native.Find(id) is not { } unit) { warnings.Add("Missing unit definition."); return null; }
                if (!string.Equals(Attribute(unit, "UnitType")?.Text.Trim('.'), "LENGTHUNIT", StringComparison.OrdinalIgnoreCase)) continue;
                if (UnitScale(unit, [], 0) is not { } scale) { warnings.Add("Unusable project length units; storey elevations are null."); return null; }
                scales.Add(scale);
            }
        }
        if (scales.Distinct().Count() > 1) { warnings.Add("Ambiguous project length units; storey elevations are null."); return null; }
        return scales.Count == 0 ? 1 : scales[0]; // Geometry's absent-unit default is metres.

        double? UnitScale(IfcEntityRef unit, HashSet<ulong> visited, int depth)
        {
            token.ThrowIfCancellationRequested();
            if (depth >= 16 || !visited.Add(unit.ExpressId)) return null;
            if (!string.Equals(Attribute(unit, "UnitType")?.Text.Trim('.'), "LENGTHUNIT", StringComparison.OrdinalIgnoreCase)) return null;
            if (unit.IsA("IfcSIUnit"))
            {
                if (!string.Equals(Attribute(unit, "Name")?.Text.Trim('.'), "METRE", StringComparison.OrdinalIgnoreCase)) return null;
                return (Attribute(unit, "Prefix")?.Text.Trim('.').ToUpperInvariant() ?? "") switch
                {
                    "" => 1, "EXA" => 1e18, "PETA" => 1e15, "TERA" => 1e12, "GIGA" => 1e9, "MEGA" => 1e6,
                    "KILO" => 1e3, "HECTO" => 1e2, "DECA" => 1e1, "DECI" => 1e-1, "CENTI" => 1e-2,
                    "MILLI" => 1e-3, "MICRO" => 1e-6, "NANO" => 1e-9, "PICO" => 1e-12, "FEMTO" => 1e-15, "ATTO" => 1e-18, _ => null,
                };
            }
            if (!unit.IsA("IfcConversionBasedUnit")) return null;
            if (unit.IsA("IfcConversionBasedUnitWithOffset") && Attribute(unit, "ConversionOffset") is { } offset &&
                (offset.Kind == IfcValueKind.Real ? offset.Real != 0 : offset.Kind != IfcValueKind.Integer || offset.Integer != 0)) return null;
            var factor = References(unit, "ConversionFactor", token).ToArray();
            if (factor.Length != 1 || native.Find(factor[0]) is not { } measure) return null;
            if (AttributeIndex(measure, "ValueComponent") is not { } attribute) return null;
            var raw = ElementCondition.Unwrap(ReadValue(native, measure, [attribute], token));
            var components = References(measure, "UnitComponent", token).ToArray();
            if (raw is not double ratio || components.Length != 1 || native.Find(components[0]) is not { } baseUnit) return null;
            var result = ratio * UnitScale(baseUnit, visited, depth + 1);
            return result is > 0 && double.IsFinite(result.Value) ? result : null;
        }
    }
}
