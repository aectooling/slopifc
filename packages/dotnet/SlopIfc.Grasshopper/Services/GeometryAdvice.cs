using System.Text.Json;

namespace SlopIfc.Grasshopper.Services;

internal static class GeometryAdvice
{
    private static readonly JsonElement Catalogue = Load();
    private static JsonElement Load()
    {
        using var stream = typeof(GeometryAdvice).Assembly.GetManifestResourceStream("SlopIfc.GeometryAdvice.json")!;
        using var document = JsonDocument.Parse(stream);
        return document.RootElement.Clone();
    }

    internal static (string Happened, string Check) Get(string reason, string detail, string origin)
    {
        var found = Catalogue.GetProperty("pairs").TryGetProperty(reason + ":" + detail, out var pair);
        var happened = found ? pair.GetProperty("happened").GetString()! : reason.Replace('_', ' ') + " (" + detail.Replace('_', ' ') + ")";
        var normalized = origin is "model" or "engine" or "tolerance" ? origin : "unknown";
        var check = found && pair.TryGetProperty("specialCheck", out var special) ? special.GetString()! :
            normalized == "model" && found ? pair.GetProperty("check").GetString()! :
            normalized == "model" && Catalogue.GetProperty("reasons").TryGetProperty(reason, out var advice) ? advice.GetString()! :
            Catalogue.GetProperty("checks").GetProperty(normalized).GetString()!;
        return (Host(happened), Host(check));
    }

    private static string Host(string text) => text.Replace("{host}", "SlopIfc engine").Replace("{view}", "Grasshopper meshes");
}
