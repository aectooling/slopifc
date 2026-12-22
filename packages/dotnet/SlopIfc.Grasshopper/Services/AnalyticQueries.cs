using System.Text.Json;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

public enum AnalyticKind { Auto, Axis, Outline, Prism, Placement, Box, Grid }
public enum AnalyticSource { PreferAuthored, AuthoredOnly, DerivedOnly }
public sealed record AnalyticProduct(ElementGoo Element, string Status, JsonElement[] Records, AnalyticKind AutoKind);

public static class AnalyticSelection
{
    public static string Name(AnalyticKind kind) => kind switch
    {
        AnalyticKind.Axis => "axis", AnalyticKind.Outline => "outline", AnalyticKind.Prism => "prism",
        AnalyticKind.Placement => "placement", AnalyticKind.Box => "box", AnalyticKind.Grid => "grid_axis",
        _ => throw new ArgumentException("Auto must be resolved per product."),
    };
    public static AnalyticKind ParseKind(string text) => text.Trim().ToLowerInvariant() switch
    {
        "auto" => AnalyticKind.Auto, "axis" => AnalyticKind.Axis, "outline" => AnalyticKind.Outline,
        "prism" or "volume" or "prism/volume" => AnalyticKind.Prism, "placement" => AnalyticKind.Placement,
        "box" => AnalyticKind.Box, "grid" or "grid_axis" => AnalyticKind.Grid,
        _ => throw new ArgumentException("Kind must be Auto, Axis, Outline, Prism/Volume, Placement, Box or Grid."),
    };
    public static AnalyticSource ParseSource(string text) => text.Trim().ToLowerInvariant() switch
    {
        "prefer authored" => AnalyticSource.PreferAuthored, "authored only" => AnalyticSource.AuthoredOnly,
        "derived only" => AnalyticSource.DerivedOnly,
        _ => throw new ArgumentException("Source must be Prefer authored, Authored only or Derived only."),
    };
    public static JsonElement[] Select(AnalyticProduct product, AnalyticKind kind, AnalyticSource source)
    {
        if (kind == AnalyticKind.Auto)
            kind = product.Records.Any(r => r.GetProperty("kind").GetString() == "axis" && r.GetProperty("reference").GetString() == "directrix")
                ? AnalyticKind.Axis : product.AutoKind;
        var records = product.Records.Where(r => r.GetProperty("kind").GetString() == Name(kind)).ToArray();
        bool Source(JsonElement r, string value) => r.GetProperty("source").GetString() == value;
        bool Complete(JsonElement r) => r.GetProperty("status").GetString() == "complete";
        var chosen = source switch
        {
            AnalyticSource.AuthoredOnly => "authored", AnalyticSource.DerivedOnly => "derived",
            _ => records.Any(r => Source(r, "authored") && Complete(r)) ? "authored"
                : records.Any(r => Source(r, "derived") && Complete(r)) ? "derived"
                : records.Any(r => Source(r, "authored")) ? "authored" : "derived",
        };
        // Keep every candidate from the chosen source, including explicit failures; never mix sources.
        return records.Where(r => Source(r, chosen)).ToArray();
    }
}

public sealed partial class ModelSession
{
    public ulong[] AnalyticProductIds(CancellationToken token = default) => Read((native, cancellation) =>
        native.QueryType("IfcProduct").Select(e => { cancellation.ThrowIfCancellationRequested(); return e.ExpressId; }).Order().ToArray(), token);

    /// <summary>Owned v1 records. Each native query and metadata capture leases at most 128 products;
    /// conversion, progress callbacks and the next slice run outside that lease.</summary>
    public IReadOnlyDictionary<ulong, AnalyticProduct> QueryAnalytic(ulong[] ids, AnalyticKind kind = AnalyticKind.Auto,
        CancellationToken token = default, Action<int>? sliceCompleted = null)
    {
        token.ThrowIfCancellationRequested();
        if (!Enum.IsDefined(kind)) throw new ArgumentOutOfRangeException(nameof(kind));
        var result = new Dictionary<ulong, AnalyticProduct>();
        foreach (var batch in ids.Distinct().Chunk(128))
        {
            token.ThrowIfCancellationRequested();
            var slice = Read((native, cancellation) =>
            {
                var mask = kind switch
                {
                    AnalyticKind.Axis => AnalyticKinds.Axis, AnalyticKind.Outline => AnalyticKinds.Outline,
                    AnalyticKind.Prism => AnalyticKinds.Prism, AnalyticKind.Placement => AnalyticKinds.Placement,
                    AnalyticKind.Box => AnalyticKinds.Box, AnalyticKind.Grid => AnalyticKinds.GridAxis, _ => AnalyticKinds.All,
                };
                using var document = WithGeometryModel(model => model.QueryAnalyticDocument(batch, mask, cancellation), cancellation);
                if (document.RootElement.GetProperty("format_version").GetInt32() != 1) throw new IfcException("Unsupported analytic query format.");
                return document.RootElement.GetProperty("products").EnumerateArray().Select(p =>
                {
                    cancellation.ThrowIfCancellationRequested();
                    var id = ulong.Parse(p.GetProperty("express_id").GetString()!, System.Globalization.CultureInfo.InvariantCulture);
                    var e = EntityInputs.Resolve(native, id);
                    var auto = new[] { "IfcColumn", "IfcBeam", "IfcMember", "IfcPile", "IfcWall" }.Any(e.IsA) ? AnalyticKind.Axis
                        : new[] { "IfcSlab", "IfcPlate", "IfcCovering", "IfcFooting" }.Any(e.IsA) ? AnalyticKind.Outline
                        : e.IsA("IfcSpace") ? AnalyticKind.Prism : e.IsA("IfcGrid") ? AnalyticKind.Grid : AnalyticKind.Placement;
                    return new AnalyticProduct(Capture(e), p.GetProperty("status").GetString()!,
                        p.GetProperty("records").EnumerateArray().Select(r => r.Clone()).ToArray(), auto);
                }).ToArray();
            }, token);
            foreach (var product in slice) result.Add(product.Element.Value.ExpressId, product);
            sliceCompleted?.Invoke(result.Count);
        }
        token.ThrowIfCancellationRequested(); ObjectDisposedException.ThrowIf(!IsAlive, this);
        return result;
    }
}
