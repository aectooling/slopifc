using System.Globalization;

namespace SlopIfc.Grasshopper.Services;

public sealed partial class ModelSession
{
    private string projectName = "", unitsSummary = "", georeferencingSummary = "", info = "";
    public string ProjectName { get { EnsureDetails(); return projectName; } }
    public string UnitsSummary { get { EnsureDetails(); return unitsSummary; } }
    public string GeoreferencingSummary { get { EnsureDetails(); return georeferencingSummary; } }
    public string Info { get { EnsureDetails(); return info; } }

    private void ReadModelInfo(long size, CancellationToken token)
    {
        // Without schema tables, subtypes and attribute names are unknown: say so rather than
        // report authored values as absent. Exact type queries still work.
        IReadOnlyList<IfcEntityRef> products = [];
        string? unavailable = null;
        try { products = reader.QueryType("IfcProduct"); }
        // Parser status 3. Edit exceptions number their statuses separately.
        catch (IfcException error) when (error is not IfcEditException && error.NativeStatus == 3)
        {
            unavailable = $"Unavailable: {error.Message}";
        }
        // IfcProject and IfcBuildingStorey have no subtypes.
        var projects = reader.QueryType("IfcProject", false);
        var unknown = $"Unavailable for schema {Schema}";
        projectName = unavailable is not null ? unknown : string.Join("; ", projects.Select(p => StringAttribute(p, "Name")));
        var units = new List<string>();
        foreach (var project in projects)
        {
            foreach (var (dimension, unit) in ProjectUnits(project, token))
                units.Add((dimension.Length == 0 ? "Unit" : dimension) + ": " + FormatUnit(unit, token));
        }
        unitsSummary = unavailable is not null ? unknown : units.Count == 0 ? "No project units authored" : string.Join("; ", units.Distinct());
        // An applied model that changed geometry reads its own projection.
        var geo = EditedGeometry is { } overlay ? overlay.GetGeoreferencing() : source.Eager.GetGeoreferencing();
        // Retain operation status rather than claiming that a map transform was applied.
        var operations = geo.GetProperty("operations").EnumerateArray().Select(operation =>
        {
            var crs = operation.TryGetProperty("crs", out var context) ? TypedValues.Text(context, "name") : "";
            return $"{(crs.Length > 0 ? crs : "Unnamed CRS")} · {TypedValues.Text(operation, "status")} · map operation #{TypedValues.Text(operation, "id")}";
        }).ToArray();
        georeferencingSummary = operations.Length == 0 ? "No map conversion authored" : string.Join("\n", operations);
        var productCounts = new Dictionary<string, int>(StringComparer.Ordinal);
        foreach (var entity in products)
        {
            token.ThrowIfCancellationRequested();
            var name = TypeName(entity);
            productCounts[name] = productCounts.GetValueOrDefault(name) + 1;
        }
        var counts = unavailable is not null ? [$"  {unavailable}"] : productCounts.OrderBy(g => g.Key, StringComparer.Ordinal)
            .Select(g => $"  {g.Key}: {g.Value.ToString("N0", CultureInfo.InvariantCulture)}").ToArray();
        token.ThrowIfCancellationRequested();
        var storeys = reader.QueryType("IfcBuildingStorey", false).Select(e =>
            $"  {(unavailable is not null ? "(name unavailable)" : StringAttribute(e, "Name"))} #{e.ExpressId}").ToArray();
        info = $"{(source.Virtual ? "Created in memory" : "File")}: {Path}\nSize: {size.ToString("N0", CultureInfo.InvariantCulture)} bytes\nProject: {projectName}\nSchema: {Schema}\nEntities: {EntityCount.ToString("N0", CultureInfo.InvariantCulture)}\nUnits: {unitsSummary}\nProducts by type:\n{string.Join("\n", counts)}\nStoreys:\n{string.Join("\n", storeys)}";
    }

    /// <summary>The units a project assigns, with their unit types (empty for a currency).</summary>
    internal IEnumerable<(string Dimension, IfcEntityRef Unit)> ProjectUnits(IfcEntityRef project, CancellationToken token)
    {
        foreach (var assignment in References(project, "UnitsInContext", token))
            foreach (var id in References(EntityInputs.Resolve(reader, assignment), "Units", token))
            {
                token.ThrowIfCancellationRequested();
                var unit = EntityInputs.Resolve(reader, id);
                yield return (Attribute(unit, "UnitType")?.Text.Trim('.') ?? "", unit);
            }
    }

    private static readonly string[] MaterialParts = ["Materials", "Material", "MaterialLayers", "MaterialConstituents", "MaterialProfiles",
        "ForLayerSet", "ForProfileSet", "ForProfileEndSet"];
    /// <summary>A row key and the name of each IfcMaterial in a material definition; no name for a record that cannot be read.</summary>
    internal (string Key, string? Name)[] MaterialNames(ulong material, CancellationToken token)
    {
        var names = new List<(string, string?)>();
        Walk(material, 0);
        return names.ToArray();
        void Walk(ulong id, int depth)
        {
            token.ThrowIfCancellationRequested();
            if (depth >= 32) return;
            var key = "#" + id.ToString(CultureInfo.InvariantCulture);
            ulong[] parts;
            try
            {
                if (reader.Find(id) is not { } entity) return;
                if (entity.IsA("IfcMaterial"))
                {
                    var name = StringAttribute(entity, "Name");
                    names.Add((name.Length > 0 ? name : key, name));
                }
                parts = MaterialParts.SelectMany(part => References(entity, part, token)).ToArray();
            }
            catch (IfcException) { names.Add((key, null)); return; }
            foreach (var part in parts) Walk(part, depth + 1);
        }
    }

    internal string FormatUnit(IfcEntityRef unit, CancellationToken token, int depth = 0)
    {
        token.ThrowIfCancellationRequested();
        if (depth >= 24) return "unit (depth limit)";
        var name = Attribute(unit, "Name")?.Text ?? "";
        if (unit.IsA("IfcSIUnit") && name.Length > 0) return UnitFormatting.Symbol(name, Attribute(unit, "Prefix")?.Text ?? "");
        if (name.Length > 0) return name.Trim('.');
        if (unit.IsA("IfcDerivedUnit"))
        {
            var parts = new List<string>();
            foreach (var id in References(unit, "Elements", token))
            {
                var element = EntityInputs.Resolve(reader, id);
                var exponent = Attribute(element, "Exponent")?.Integer ?? 1;
                foreach (var target in References(element, "Unit", token))
                    parts.Add(FormatUnit(EntityInputs.Resolve(reader, target), token, depth + 1) + (exponent == 1 ? "" : "^" + exponent));
            }
            if (parts.Count > 0) return string.Join("·", parts);
        }
        if (Attribute(unit, "Currency") is { Kind: IfcValueKind.Enumeration or IfcValueKind.String } currency) return currency.Text.Trim('.');
        return TypeName(unit) + " #" + unit.ExpressId;
    }
}
