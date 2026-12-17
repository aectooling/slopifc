using System.Text.Json;

namespace SlopIfc.Grasshopper.Services;

/// <summary>Wrapper types of the standard Pset templates the viewer indexes (buildingSMART PSDs
/// for the six common building element sets, per schema release).</summary>
internal static class PsetTemplates
{
    private static readonly Dictionary<string, Dictionary<string, (string Type, string Kind)>> Index = Load();

    private static Dictionary<string, Dictionary<string, (string Type, string Kind)>> Load()
    {
        using var stream = typeof(PsetTemplates).Assembly.GetManifestResourceStream("SlopIfc.PsetTemplates.json")!;
        using var document = JsonDocument.Parse(stream);
        var index = new Dictionary<string, Dictionary<string, (string, string)>>(StringComparer.OrdinalIgnoreCase);
        foreach (var release in document.RootElement.EnumerateObject())
        {
            var properties = new Dictionary<string, (string, string)>(StringComparer.Ordinal);
            foreach (var set in release.Value.EnumerateArray())
                foreach (var property in set.GetProperty("properties").EnumerateArray())
                    // Enumerated templates have no single-value type.
                    if (property.GetProperty("type").ValueKind == JsonValueKind.String)
                        properties[set.GetProperty("name").GetString() + "." + property.GetProperty("name").GetString()] =
                        (property.GetProperty("type").GetString()!.ToUpperInvariant(), property.GetProperty("kind").GetString()!);
            index[release.Name] = properties;
        }
        return index;
    }

    /// <summary>The template wrapper for a value of <paramref name="kind"/>, or null when the property
    /// has no template, the template is not a single value, or the kind does not fit it.</summary>
    internal static string? Wrapper(string schema, string set, string property, IfcEditValueKind kind)
    {
        var release = schema.StartsWith("IFC4X3", StringComparison.OrdinalIgnoreCase) ? "IFC4X3_ADD2" :
            schema.StartsWith("IFC4", StringComparison.OrdinalIgnoreCase) ? "IFC4" :
            schema.StartsWith("IFC2X3", StringComparison.OrdinalIgnoreCase) ? "IFC2X3" : null;
        if (release is null || !Index.TryGetValue(release, out var properties) ||
            !properties.TryGetValue(set + "." + property, out var template)) return null;
        var fits = template.Kind switch
        {
            "string" => kind == IfcEditValueKind.String,
            "boolean" => kind == IfcEditValueKind.Boolean,
            "real" => kind == IfcEditValueKind.Real64,
            _ => false, // Enumerated templates are IfcPropertyEnumeratedValue, not a single value.
        };
        return fits ? template.Type : null;
    }
}
