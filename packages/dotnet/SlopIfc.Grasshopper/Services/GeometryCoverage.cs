using System.Globalization;
using System.Text;
using Grasshopper.Kernel;

namespace SlopIfc.Grasshopper.Services;

/// <summary>Aggregate counts stay exact when public details are truncated; origin groups overlap.</summary>
internal static class GeometryCoverage
{
    internal const ulong DetailCapacity = 5000;
    internal sealed record CoverageMessage(GH_RuntimeMessageLevel Level, string Text);

    internal static CoverageMessage? Message(GeometryDiagnosticReport? report, IReadOnlySet<ulong> meshes)
    {
        if (report is null) return new(GH_RuntimeMessageLevel.Warning, "IFC geometry coverage is unavailable; completeness could not be checked.");
        if (report.Failure is { } failure)
            return new(GH_RuntimeMessageLevel.Error, $"IFC geometry failed: {failure}; no geometry from this result is usable. Product {report.FailureProductId}, item {report.FailureItemId}. Connect Report to Geometry Issues.");
        var counts = report.Counts;
        var products = counts.GetProperty("products");
        var omitted = products.GetProperty("unsupported").GetUInt64() + products.GetProperty("failed").GetUInt64();
        var partial = products.GetProperty("partial").GetUInt64();
        var origins = counts.GetProperty("origins").EnumerateObject().Where(p => p.Value.GetUInt64() > 0).ToArray();
        if (omitted == 0 && partial == 0 && origins.Length == 0 && !report.Truncated) return null;
        var toleranceOnly = origins.Length > 0 && origins.All(p => p.Name == "tolerance");
        var text = new StringBuilder($"IFC geometry: {omitted} not shown; {partial} partial elements. ");
        if (origins.Length > 0)
        {
            text.Append("By origin (elements can overlap");
            if (report.Truncated) text.Append("; shown/retained split uses retained details only");
            text.Append("): ");
            text.AppendJoin("; ", origins.Select(origin =>
            {
                var ids = report.Records.Where(r => r.Reason != "absent_representation" && r.Origin == origin.Name && r.ProductId != "0")
                    .Select(r => ulong.Parse(r.ProductId, CultureInfo.InvariantCulture)).Distinct().ToArray();
                var notShown = ids.Count(id => !meshes.Contains(id));
                var retained = ids.Length - notShown;
                return $"{origin.Name}: {origin.Value.GetUInt64()} affected ({notShown} not shown, {retained} with meshes)";
            }));
            text.Append(". ");
        }
        if (toleranceOnly) text.Append("Tolerance clean-up only. ");
        if (report.Truncated) text.Append($"Diagnostic details truncated: {report.StoredCount}/{report.ObservedCount} stored; some causes are unavailable. ");
        text.Append("Connect Report to Geometry Issues for elements and advice.");
        return new(toleranceOnly ? GH_RuntimeMessageLevel.Remark : GH_RuntimeMessageLevel.Warning, text.ToString());
    }

    internal static string Summary(GeometryDiagnosticReport? report)
    {
        if (report is null) return "IFC geometry coverage: unavailable. Connect Report to Geometry Issues.";
        var counts = report.Counts;
        var products = counts.GetProperty("products");
        var unsupported = products.GetProperty("unsupported").GetUInt64();
        var failed = products.GetProperty("failed").GetUInt64();
        var summary = new StringBuilder()
            .Append($"IFC geometry coverage (selected scopes): {counts.GetProperty("attempted_products").GetUInt64()} attempted products; ")
            .Append($"{counts.GetProperty("exported_products").GetUInt64()} exported; ")
            .Append($"{products.GetProperty("complete").GetUInt64()} complete; {products.GetProperty("partial").GetUInt64()} partial; ")
            .Append($"{unsupported + failed} omitted ({unsupported} unsupported, {failed} failed); ")
            .Append($"{products.GetProperty("empty").GetUInt64()} empty (no emitted geometry).")
            .Append($"\nGeometry fallback events: {counts.GetProperty("occurrences").GetProperty("fallback_events").GetUInt64()}.");
        foreach (var reason in counts.GetProperty("reasons").EnumerateObject())
            if (reason.Name != "absent_representation" && reason.Value.GetUInt64() is > 0 and var count)
                summary.Append($"\n{reason.Name}: {count} affected products");
        summary.Append($"\nDiagnostic causes retained: {report.StoredCount}/{report.ObservedCount}. Connect Report to Geometry Issues for elements and advice.");
        if (report.Truncated)
            summary.Append("\nDiagnostic details truncated; aggregate counts include all observed products. Missing causes may also reflect sparse per-item detail overflow. Narrow Elements to inspect more details.");
        if (report.Failure is { } failure)
            summary.Append($"\nWhole-result failure: {failure}; no geometry is usable. Product {report.FailureProductId}, item {report.FailureItemId}.");
        return summary.ToString();
    }
}
