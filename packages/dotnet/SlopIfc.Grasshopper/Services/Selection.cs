using System.Text;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

public sealed record SelectionChoice(string Name, ulong Count, string[] Types, bool Common, bool Product = false);
public sealed record SelectionResult(ElementGoo[] Elements, string[] Warnings);
public sealed record FindResult(ElementGoo?[] Elements, string?[] Warnings);

public sealed partial class ModelSession
{
    // Resolve families against this session's schema, rather than a cross-schema type ID table.
    private static readonly (string Name, string[] Roots)[] CommonFamilies =
    [
        ("Walls", ["IfcWall", "IfcWallStandardCase"]), ("Slabs", ["IfcSlab", "IfcSlabStandardCase"]),
        ("Roofs", ["IfcRoof"]), ("Doors", ["IfcDoor", "IfcDoorStandardCase"]),
        ("Windows", ["IfcWindow", "IfcWindowStandardCase"]), ("Columns", ["IfcColumn", "IfcColumnStandardCase"]),
        ("Beams", ["IfcBeam", "IfcBeamStandardCase"]), ("Stairs", ["IfcStair", "IfcStairFlight"]),
        ("Railings", ["IfcRailing"]), ("Coverings", ["IfcCovering"]),
        ("Curtain walls", ["IfcCurtainWall", "IfcPlate", "IfcMember"]),
        ("Ramps", ["IfcRamp", "IfcRampFlight"]), ("Foundations", ["IfcFooting", "IfcPile"]),
        ("Openings", ["IfcOpeningElement"]),
        ("Furniture", ["IfcFurnishingElement"]), ("Spaces", ["IfcSpace"]), ("MEP", ["IfcDistributionElement"]),
    ];
    private SelectionChoice[]? selectionChoices;
    private (IfcEntityRef Entity, bool Spatial)[]? defaultSelection;

    private (IfcEntityRef Entity, bool Spatial)[] DefaultSelection(ModelReader native, CancellationToken token)
    {
        if (defaultSelection is not null) return defaultSelection;
        var classes = new Dictionary<uint, (bool Excluded, bool Spatial)>();
        var products = new List<(IfcEntityRef Entity, bool Spatial)>();
        foreach (var entity in native.QueryType("IfcProduct"))
        {
            token.ThrowIfCancellationRequested();
            var typeId = entity.TypeId;
            if (!classes.TryGetValue(typeId, out var flags))
            {
                flags = (entity.IsA("IfcOpeningElement") || entity.IsA("IfcVirtualElement"),
                    entity.IsA("IfcSpatialElement") || entity.IsA("IfcSpatialStructureElement"));
                if (typeId != uint.MaxValue) classes.Add(typeId, flags);
            }
            if (!flags.Excluded) products.Add((entity, flags.Spatial));
        }
        return defaultSelection = products.OrderBy(product => product.Entity.ExpressId).ToArray();
    }
    public SelectionChoice[] GetSelectionChoices(CancellationToken token = default) => Read((native, cancellation) =>
    {
        if (selectionChoices is null)
        {
            var concrete = new List<SelectionChoice>();
            var families = CommonFamilies.Select(f => (f.Name, Types: new List<SelectionChoice>())).ToArray();
            foreach (var available in AvailableTypes)
            {
                cancellation.ThrowIfCancellationRequested();
                var representative = native.QueryType(available.Type, false)[0];
                var type = new SelectionChoice(IfcTypeNames.Display(available.Type), available.Count, [available.Type], false, representative.IsA("IfcProduct"));
                concrete.Add(type);
                for (var i = 0; i < families.Length; i++)
                    if (CommonFamilies[i].Roots.Any(root => representative.IsA(root))) families[i].Types.Add(type);
            }
            selectionChoices = families.Select(f => new SelectionChoice(f.Name, f.Types.Aggregate(0UL, (n, t) => n + t.Count),
                f.Types.SelectMany(t => t.Types).ToArray(), true)).Concat(concrete).ToArray();
        }
        // Menu callers cannot mutate session storage.
        return selectionChoices.Select(c => c with { Types = c.Types.ToArray() }).ToArray();
    }, token);

    public SelectionResult SelectElements(string[] types, string[] storeyNames, ElementGoo[] storeyElements,
        bool includeSubtypes = true, CancellationToken token = default, Action<string>? report = null) => Read((native, cancellation) =>
    {
        EntityInputs.Validate(storeyElements);
        var storeys = new HashSet<ulong>();
        var warnings = new HashSet<string>();
        foreach (var element in storeyElements)
        {
            cancellation.ThrowIfCancellationRequested();
            if (!ReferenceEquals(element.Value.Session, this) || !EntityInputs.Resolve(native, element.Value.ExpressId).IsA("IfcBuildingStorey"))
                throw new ArgumentException("Storeys must be storey Elements from the selected model.");
            storeys.Add(element.Value.ExpressId);
        }
        var namedStoreys = storeyNames.Length > 0 ? native.QueryType("IfcBuildingStorey") : [];
        foreach (var name in storeyNames)
        {
            cancellation.ThrowIfCancellationRequested();
            var matches = namedStoreys.Where(s => StringAttribute(s, "Name").Equals(name, StringComparison.OrdinalIgnoreCase)).ToArray();
            foreach (var match in matches) storeys.Add(match.ExpressId);
            if (matches.Length == 0) warnings.Add($"Storey '{name}' is absent from this model.");
            if (matches.Length > 1) warnings.Add($"Storey name '{name}' identifies {matches.Length} storeys; all are included. Wire a storey Element to disambiguate.");
        }
        var filterStoreys = storeyNames.Length + storeyElements.Length > 0;
        var index = filterStoreys ? GetSpatialIndex(cancellation) : null;
        var requested = types.Select(t => t.Trim()).Where(t => t.Length > 0).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        var result = new List<ElementGoo>();
        var ambiguous = 0;
        void Add(IfcEntityRef entity)
        {
            cancellation.ThrowIfCancellationRequested();
            if (index is not null)
            {
                var storey = index.ResolveStorey(entity.ExpressId, cancellation);
                if (storey.Ambiguous) ambiguous++;
                if (storey.Id is not { } id || !storeys.Contains(id)) return;
            }
            result.Add(Capture(entity));
        }
        void Select(IEnumerable<IfcEntityRef> candidates, int count)
        {
            foreach (var entity in candidates)
            {
                var previous = result.Count;
                Add(entity);
                // Avoid frequent UI progress callbacks for large selections.
                if (result.Count != previous && result.Count % 8192 == 0)
                    report?.Invoke($"Selecting elements {result.Count}/{count}");
            }
        }
        if (requested.Length == 0)
        {
            var products = DefaultSelection(native, cancellation);
            if (products.Length == 0 && native.QueryType("IfcProduct").Count == 0)
                warnings.Add("Type or group 'IfcProduct' is absent from this model.");
            Select(products.Where(p => !filterStoreys || !p.Spatial).Select(p => p.Entity), products.Length);
        }
        else
        {
            var choices = GetSelectionChoices(cancellation);
            var matchesById = new Dictionary<ulong, IfcEntityRef>();
            var spatialByType = new Dictionary<uint, bool>();
            bool IsSpatial(IfcEntityRef entity)
            {
                var key = entity.TypeId;
                if (spatialByType.TryGetValue(key, out var spatial)) return spatial;
                spatial = entity.IsA("IfcSpatialElement") || entity.IsA("IfcSpatialStructureElement");
                if (key != uint.MaxValue) spatialByType.Add(key, spatial);
                return spatial;
            }
            foreach (var requestedType in requested)
            {
                cancellation.ThrowIfCancellationRequested();
                var common = choices.FirstOrDefault(c => c.Common && c.Name.Equals(requestedType, StringComparison.OrdinalIgnoreCase));
                var queries = common?.Types ?? [requestedType];
                var found = false;
                foreach (var query in queries)
                {
                    cancellation.ThrowIfCancellationRequested();
                    // Explicit spatial classes and families are exempt from implicit filtering.
                    var explicitSpatial = !new[] { "IfcRoot", "IfcObjectDefinition", "IfcObject", "IfcProduct" }
                        .Contains(query, StringComparer.OrdinalIgnoreCase);
                    foreach (var entity in native.QueryType(query, common is null && includeSubtypes))
                    {
                        cancellation.ThrowIfCancellationRequested();
                        found = true;
                        if (filterStoreys && !explicitSpatial && IsSpatial(entity)) continue;
                        matchesById.TryAdd(entity.ExpressId, entity);
                    }
                }
                if (!found) warnings.Add($"Type or group '{requestedType}' is absent from this model.");
            }
            Select(matchesById.Values.OrderBy(entity => entity.ExpressId), matchesById.Count);
        }
        if (ambiguous > 0) warnings.Add($"{ambiguous} elements have ambiguous containment and were excluded by the storey filter.");
        return new SelectionResult(result.ToArray(), warnings.ToArray());
    }, token);

    public ElementGoo?[] FindElements(string[] globalIds, string[] expressIds, CancellationToken token = default) =>
        FindElementsWithDiagnostics(globalIds, expressIds, token).Elements;

    private Dictionary<string, List<ulong>>? duplicateGlobalIds;

    private Dictionary<string, List<ulong>> DuplicateGlobalIds(ModelReader native, CancellationToken token)
    {
        if (duplicateGlobalIds is not null) return duplicateGlobalIds;
        var roots = native.QueryType("IfcRoot");
        var firstByGlobalId = new Dictionary<string, ulong>(roots.Count, StringComparer.Ordinal);
        var duplicates = new Dictionary<string, List<ulong>>(StringComparer.Ordinal);
        foreach (var batch in roots.Chunk(4096))
        {
            token.ThrowIfCancellationRequested();
            var metadata = native.ProjectMetadata(batch.Select(e => e.ExpressId).ToArray());
            for (var i = 0; i < batch.Length; i++)
            {
                var guid = metadata.GetGlobalId(i);
                if (guid is null || !IsGlobalId(guid)) continue;
                var id = metadata.ExpressIds[i];
                if (firstByGlobalId.TryAdd(guid, id)) continue;
                if (!duplicates.TryGetValue(guid, out var ids)) duplicates.Add(guid, ids = [firstByGlobalId[guid]]);
                ids.Add(id);
            }
        }
        foreach (var ids in duplicates.Values) ids.Sort();
        return duplicateGlobalIds = duplicates;
    }

    // The native index checks the encoded byte length, including nonstandard GlobalIds.
    private static bool IsGlobalId(string value) => Encoding.UTF8.GetByteCount(value) == 22;

    internal FindResult FindElementsWithDiagnostics(string[] globalIds, string[] expressIds, CancellationToken token) => Read((native, cancellation) =>
    {
        var result = new ElementGoo?[globalIds.Length + expressIds.Length];
        var warnings = new string?[result.Length];
        for (var i = 0; i < globalIds.Length; i++)
        {
            cancellation.ThrowIfCancellationRequested();
            var guid = globalIds[i] ?? string.Empty;
            // Preserve exact indexable values, including significant whitespace.
            if (!IsGlobalId(guid)) guid = guid.Trim();
            string reason;
            if (guid.Length == 0) reason = "No GlobalId.";
            else if (!IsGlobalId(guid)) reason = $"Malformed GlobalId '{guid}'.";
            else if (native.FindByGuid(guid) is not { } entity) reason = $"GlobalId '{guid}' is not in this model.";
            else if (DuplicateGlobalIds(native, cancellation).TryGetValue(guid, out var matches))
                reason = $"GlobalId '{guid}' is ambiguous. Matched Express IDs: {string.Join(", ", matches.Select(id => "#" + id))}.";
            else
            {
                result[i] = Capture(entity);
                continue;
            }
            warnings[i] = reason;
        }
        for (var i = 0; i < expressIds.Length; i++)
        {
            cancellation.ThrowIfCancellationRequested();
            var index = globalIds.Length + i;
            var text = expressIds[i]?.Trim() ?? string.Empty;
            if (text.Length == 0) warnings[index] = "No Express ID.";
            else if (!ulong.TryParse(text.StartsWith('#') ? text.AsSpan(1) : text.AsSpan(), System.Globalization.NumberStyles.None,
                System.Globalization.CultureInfo.InvariantCulture, out var id) || id == 0)
                warnings[index] = $"Invalid Express ID '{text}'.";
            else if (native.Find(id) is { } entity) result[index] = Capture(entity);
            else warnings[index] = $"Express ID '#{id}' is not in this model.";
        }
        return new FindResult(result, warnings);
    }, token);
}
