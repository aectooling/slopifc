using System.Drawing;
using System.Globalization;
using System.Text.RegularExpressions;
using Grasshopper.Kernel.Types;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

/// <summary>Worker-captured strings only; no native model access during document writes.</summary>
public sealed record BakeMetadata(ElementReference Element, string GlobalId, string Storey,
    ulong? StoreyId, string ObjectName, string LayerPath, Color[] LayerColors,
    IReadOnlyDictionary<string, string> UserText);

public static partial class BakeAttributes
{
    public const string OwnerKey = "IFC.BakeComponent";
    public const string PlacementWarning = "World from model is missing. Wire Geometry's World output to restore true IFC placement when Coordinate to origin is enabled.";
    private const string WorldKey = "SlopIfc.WorldFromModel", ColorKey = "SlopIfc.MaterialColor";
    [GeneratedRegex(@"\{([^{}]+)\}")]
    private static partial Regex Tokens();

    public static BakeMetadata[] Capture(IReadOnlyList<ElementReference> elements, CancellationToken token,
        string layerTemplate = "", string nameTemplate = "{Name}", string properties = "", Action<string>? report = null)
    {
        // One immutable dictionary/metadata object per IFC element, shared across mesh slots.
        var unique = elements.DistinctBy(e => (e.Session, e.ExpressId)).ToArray();
        var captured = new Dictionary<(ModelSession, ulong), BakeMetadata>();
        var selection = new BakePropertySelection(properties);
        var tokens = Tokens().Matches(layerTemplate + nameTemplate).Select(m => m.Groups[1].Value).Distinct().ToArray();
        var keys = new[] { "GlobalId", "Storey" }.Concat(tokens.Select(t => t.StartsWith("Key:", StringComparison.OrdinalIgnoreCase) ? t[4..] : t)
            .Where(t => t is not ("Building" or "Name" or "Type"))).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        foreach (var group in unique.GroupBy(e => e.Session))
        {
            token.ThrowIfCancellationRequested();
            var entries = group.ToArray();
            var ids = entries.Select(e => e.ExpressId).ToArray();
            var semantics = selection.HasProperties ? group.Key.QuerySemantics(ids, token: token, report: report) : null;
            var values = group.Key.ResolveKeys(ids, keys, token: token, report: report, semanticData: semantics);
            var buildings = tokens.Any(t => t is "Building" or "Key:Building") ? Buildings(group.Key, ids, token) : null;
            for (var i = 0; i < entries.Length; i++)
            {
                token.ThrowIfCancellationRequested();
                var element = entries[i];
                var storey = values[1][i].Value as ElementGoo;
                var issues = new HashSet<string>(StringComparer.Ordinal);
                string Resolved(string key, ResolvedValue value)
                {
                    if (value.Problem)
                    {
                        issues.Add(key + ": " + value.Source);
                        return key.Equals("Storey", StringComparison.OrdinalIgnoreCase) || key.Equals("TypeName", StringComparison.OrdinalIgnoreCase) || key.Equals("Building", StringComparison.OrdinalIgnoreCase)
                            ? "(ambiguous)" : "(conflict)";
                    }
                    return Format(value.Value, value.Unit);
                }
                var storeyName = Resolved("Storey", values[1][i]);
                string Resolve(string t)
                {
                    if (t.StartsWith("Key:", StringComparison.OrdinalIgnoreCase)) t = t[4..];
                    if (t == "Name") return Missing(element.Name);
                    if (t == "Type") return element.ConcreteType;
                    if (t == "Building") return Resolved("Building", buildings![i]);
                    var k = Array.FindIndex(keys, key => key.Equals(t, StringComparison.OrdinalIgnoreCase));
                    if (k < 0) return "(none)";
                    return Resolved(keys[k], values[k][i]);
                }
                string Expand(string text, bool layer) => Tokens().Replace(text, m => layer ? Sanitize(Resolve(m.Groups[1].Value)) : Resolve(m.Groups[1].Value));
                var segments = layerTemplate.Split("::", StringSplitOptions.None);
                var path = layerTemplate.Length == 0 ? "" : string.Join("::", segments.Select(s => Sanitize(Expand(s, true))));
                var colors = segments.Select(s => s.Contains("{Type}", StringComparison.Ordinal) ? PreviewColors.Category("Type:" + element.ConcreteType)
                    : s.Contains("{Storey}", StringComparison.Ordinal) && storey is not null ? PreviewColors.Category("Storey:" + storey.Value.ExpressId.ToString(CultureInfo.InvariantCulture))
                    : PreviewColors.Category("Type:" + element.ConcreteType)).ToArray();
                var text = new Dictionary<string, string>(StringComparer.Ordinal);
                if (semantics is not null)
                {
                    // Export identical values from the same source once (e.g. repeated material
                    // definitions). Preserve different provenance and conflicting values.
                    var seen = new HashSet<(string Key, string Value, string Source)>();
                    foreach (var row in semantics[element.ExpressId].Rows.Where(selection.Matches).OrderBy(r => r.Source.StartsWith("occurrence;", StringComparison.Ordinal) ? 0 : 1))
                    {
                        token.ThrowIfCancellationRequested();
                        var formatted = Format(row.Value, row.Unit);
                        if (!seen.Add((row.QualifiedKey, formatted, row.Source))) continue;
                        var key = "IFC." + row.QualifiedKey;
                        if (text.ContainsKey(key))
                        {
                            var suffix = row.Source.StartsWith("type;", StringComparison.Ordinal) ? "type" : "occurrence";
                            var candidate = key + " [" + suffix + "]";
                            for (var n = 2; text.ContainsKey(candidate); n++) candidate = key + " [" + suffix + " " + n + "]";
                            key = candidate;
                        }
                        text.Add(key, formatted);
                    }
                }
                var globalId = Format(values[0][i].Value, "");
                text["IFC.GlobalId"] = globalId;
                text["IFC.ExpressId"] = element.ExpressId.ToString(CultureInfo.InvariantCulture);
                text["IFC.IfcType"] = element.ConcreteType;
                text["IFC.Storey"] = storeyName;
                var objectName = Expand(nameTemplate, false);
                if (issues.Count > 0) text["IFC.BakeIssues"] = string.Join(" | ", issues.Order(StringComparer.Ordinal));
                captured.Add((element.Session, element.ExpressId), new(element, globalId, storeyName, storey?.Value.ExpressId,
                    objectName, path, colors, text));
            }
        }
        return elements.Select(e => captured[(e.Session, e.ExpressId)]).ToArray();
    }

    private static ResolvedValue[] Buildings(ModelSession session, ulong[] ids, CancellationToken token) => session.Read((native, cancellation) =>
    {
        var spatial = session.GetSpatialIndex(cancellation);
        return ids.Select(id =>
        {
            var visited = new HashSet<ulong>(); var found = new HashSet<ulong>(); var pending = new Stack<ulong>(); pending.Push(id);
            while (pending.TryPop(out var current))
            {
                cancellation.ThrowIfCancellationRequested();
                if (!visited.Add(current)) continue;
                var entity = EntityInputs.Resolve(native, current);
                if (entity.TypeName.Equals("IfcBuilding", StringComparison.OrdinalIgnoreCase)) { found.Add(current); continue; }
                foreach (var parent in spatial.SpatialParents(current)) pending.Push(parent);
            }
            return found.Count == 1 ? new ResolvedValue(new GH_String(session.StringAttribute(EntityInputs.Resolve(native, found.Single()), "Name")), "", true, "building relationship")
                : new ResolvedValue(null, "", false, "Ambiguous building relationships: " + string.Join(", ", found.Order().Select(id => "#" + id)), Problem: found.Count > 1);
        }).ToArray();
    }, token);

    private static string Missing(string? value) => string.IsNullOrWhiteSpace(value) ? "(none)" : value;
    public static string Format(IGH_Goo? value, string unit) => Missing(value switch
    {
        ElementGoo e => e.Value.Name,
        GH_Number number => number.Value.ToString("R", CultureInfo.InvariantCulture),
        GH_Integer integer => integer.Value.ToString(CultureInfo.InvariantCulture),
        GH_Boolean boolean => boolean.Value ? "true" : "false",
        _ => value?.ToString(),
    }) + (unit.Length == 0 ? "" : " " + unit);

    /// <summary>Tokens cannot inject nested layers. Only literal :: in the template creates nesting.</summary>
    public static string Sanitize(string value)
    {
        var cleaned = new string(value.Select(c => char.IsControl(c) || "<>/\\\"?*|:=[]".Contains(c) ? '_' : c).ToArray()).Trim();
        cleaned = Missing(cleaned);
        // Rhino also rejects some leading/trailing punctuation and reserved names.
        if (!ModelComponent.IsValidComponentName(cleaned)) cleaned = "_" + cleaned.Trim('.', ' ') + "_";
        return ModelComponent.IsValidComponentName(cleaned) ? cleaned : "_(none)_";
    }

    /// <summary>Preserves caller attributes (e.g. a chosen bake layer) and adds prefixed IFC identity.</summary>
    public static ObjectAttributes Create(BakeMetadata metadata, ObjectAttributes? template = null)
    {
        var attributes = template?.Duplicate() ?? new ObjectAttributes();
        attributes.Name = metadata.ObjectName;
        foreach (var pair in metadata.UserText) attributes.SetUserString(pair.Key, pair.Value);
        return attributes;
    }

    // Geometry owns these instances before publication. Archivable provenance follows GH duplicates
    // without accessing the model and lets ordinary Preview bake restore the original placement.
    public static void Stamp(GeometryBase geometry, Transform world, Color color)
    {
        var matrix = new double[16];
        for (var r = 0; r < 4; r++) for (var c = 0; c < 4; c++) matrix[r * 4 + c] = world[r, c];
        geometry.UserDictionary.Set(WorldKey, matrix);
        geometry.UserDictionary.Set(ColorKey, color.ToArgb());
    }
    public static Transform? Placement(GeometryBase geometry)
    {
        if (!geometry.UserDictionary.ContainsKey(WorldKey) || geometry.UserDictionary[WorldKey] is not double[] { Length: 16 } matrix) return null;
        var transform = Transform.Identity;
        for (var r = 0; r < 4; r++) for (var c = 0; c < 4; c++) transform[r, c] = matrix[r * 4 + c];
        return transform.IsValid ? transform : null;
    }
    public static Color MaterialColor(GeometryBase geometry) => geometry.UserDictionary.ContainsKey(ColorKey) && geometry.UserDictionary[ColorKey] is int argb ? Color.FromArgb(argb) : Color.LightGray;

    public static Guid Add(RhinoDoc document, GeometryBase geometry, ObjectAttributes attributes, Transform? world)
    {
        if (world is null || world.Value.IsIdentity) return document.Objects.Add(geometry, attributes);
        using var placed = geometry.Duplicate();
        if (!world.Value.IsValid || !placed.Transform(world.Value)) throw new ArgumentException("Invalid World from model transform.");
        placed.UserDictionary.Remove(WorldKey);
        return document.Objects.Add(placed, attributes);
    }
    public static void Add(RhinoDoc document, GeometryBase geometry, BakeMetadata metadata,
        ObjectAttributes? template, List<Guid> ids, Transform? world = null)
    {
        if (!metadata.Element.Session.IsAlive) return;
        using var attributes = Create(metadata, template);
        var id = Add(document, geometry, attributes, world);
        if (id != Guid.Empty) ids.Add(id);
    }
}
